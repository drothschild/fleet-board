"""The supervisor loop on a fixture board: real fake-role child processes, real board scripts, a scripted
candidate feed (tick-plan.sh itself needs gh and is covered by the candidates suite)."""
import io
import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

BASE = Path(sys.argv.pop()).resolve()
PLUGIN = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(PLUGIN / 'fixtures' / 'supervisor'))
import driver_cases as dc  # noqa: E402
from supervisor import candidates, cli, errors, loop, scheduler, service, stuck  # noqa: E402

BRANCH = {12: 'fleet/12-add-subtract', 13: 'fleet/13-add-subtract', 14: 'fleet/14-add-subtract'}
SUP = {'reconcile_interval_seconds': 1, 'min_plan_gap_seconds': 0, 'shutdown_grace_seconds': 2, 'retry_backoff_seconds': 1,
       'aging_seconds': 900, 'provider_concurrency': {}}


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


class SpyScheduler(scheduler.Scheduler):
    def __init__(self, *a, **kw):
        super().__init__(*a, **kw)
        self.calls = []

    def admit(self, candidates, **kw):
        self.calls.append((list(candidates), dict(kw)))
        return super().admit(candidates, **kw)


class LoopCase(unittest.TestCase):
    concurrency = 2
    max_hours = 8

    def setUp(self):
        self.dir = BASE / self.id().rsplit('.', 1)[-1]
        self.dir.mkdir()
        config = dict(dc.CONFIG, supervisor=dict(SUP),
                      limits={'concurrency': self.concurrency, 'rate_limit_margin': 0, 'rate_limit_max_wait': 3600,
                              'max_hours': self.max_hours})
        self.b = dc.Board(self.dir, config)
        self.b.seed(12)
        self.cards = [12]
        self.skew = 0.0
        self.mono_skew = 0.0
        self.bad_config = None
        self.rate = None
        self.fetches = 0
        self.fetch_gate = None
        self.fetch_raises = None
        self.rows = None
        self.order = []
        self.card_fetches = []
        self.card_batch = None
        self.thread = None
        self.rc = None
        self.crash = None
        dc.worktree_ok(self.b)
        self.b.stubs['review-stages.sh'] = dc.ok('[]\n')
        self.sched = SpyScheduler(clock=self.clock)
        self.sup = loop.Supervisor(self.b.root, config_loader=self.load, state=self.b.state, driver=self.b.driver,
                                   scheduler=self.sched, fetch=self.fetch, clock=self.clock, mono=self.mono,
                                   run=self.b.run)
        self.sup.fetch_card = self.fetch_card
        self.addCleanup(self.shutdown)

    # -- injected seams ------------------------------------------------------------------------------
    def clock(self):
        return time.time() + self.skew

    def mono(self):
        return time.monotonic() + self.mono_skew

    def load(self):
        if self.bad_config:
            raise ValueError(self.bad_config)
        return self.b.config

    def fetch_card(self, root, card, run=None, now=None):
        self.order.append('card')
        self.card_fetches.append(card)
        return self.card_batch(card)

    def fetch(self, root, run=None, now=None):
        self.order.append('board')
        self.fetches += 1
        if self.fetch_gate is not None:
            self.fetch_gate.wait(20)
        if self.fetch_raises is not None:
            raise self.fetch_raises
        if self.rate is not None:
            return candidates.Batch([], self.rate, None)
        return candidates.Batch(self.rows() if self.rows else self.plan(), None, None)

    def plan(self):
        """The default feed: one ready -> implement -> review pass per seeded card."""
        rows = []
        for n in self.cards:
            note, state = self.b.note(n), self.b.card(n)['state']
            kw = dict(number=n, branch=BRANCH[n], worktree=self.b.worktree, state=state, declared_paths=['p%d' % n],
                      pr=note.get('pr') or 34)
            if note.get('pr') and state == 'in_progress' and not note.get('last_review'):
                rows.append(dc.candidate('start_review', **kw))
            elif note.get('last_review'):
                rows.append(dc.candidate('skip', **kw))
            elif state == 'in_review':
                rows.append(dc.candidate('review', round=1, **kw))
            elif state == 'in_progress':
                rows.append(dc.candidate('continue_implementor', **kw))
            else:
                rows.append(dc.candidate('start', **kw))
        return rows

    def implement_plan(self):
        """Implementation only: a card with a PR is done."""
        rows = []
        for n in self.cards:
            note, state = self.b.note(n), self.b.card(n)['state']
            kw = dict(number=n, branch=BRANCH[n], worktree=self.b.worktree, state=state, declared_paths=['p%d' % n])
            action = 'skip' if note.get('pr') else 'continue_implementor' if state == 'in_progress' else 'start'
            rows.append(dc.candidate(action, **kw))
        return rows

    # -- helpers -------------------------------------------------------------------------------------
    def add_card(self, number, state='ready'):
        self.b.seed(number, state)
        self.cards.append(number)

    def in_progress(self, number):
        """A card whose implementor already started once (what tick-plan plans continue_implementor for)."""
        self.b.seed(number, 'in_progress')
        self.b.put_note({'implementor_attempts': 1, 'branch': BRANCH[number], 'worktree': self.b.worktree,
                         'round': 0}, number)
        if number not in self.cards:
            self.cards.append(number)

    def in_review(self, number):
        self.b.seed(number, 'in_review')
        self.b.put_note({'round': 1, 'pr': 34, 'state': 'in_review', 'branch': BRANCH[number],
                         'worktree': self.b.worktree}, number)
        if number not in self.cards:
            self.cards.append(number)

    def start(self):
        def target():
            try:
                self.rc = self.sup.run()
            except BaseException as exc:  # noqa: BLE001
                self.crash = exc
        self.thread = threading.Thread(target=target, daemon=True)
        self.thread.start()

    def until(self, check, timeout=20, what='condition'):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            value = check()
            if value:
                return value
            time.sleep(0.05)
        events = [(e['type'], e['payload']) for e in list(self.b.state.events)[-8:]]
        self.fail('timed out waiting for %s; mode %s, cycle %s, events %s' % (
            what, self.mode(), self.sup.last_cycle, events))

    def finished(self, timeout=20):
        self.thread.join(timeout)
        self.assertFalse(self.thread.is_alive(), 'the supervisor did not exit')
        self.assertIsNone(self.crash)
        return self.rc

    def count(self):
        path = self.b.fake / 'count'
        return int(path.read_text()) if path.exists() else 0

    def shutdown(self):
        if self.thread is not None and self.thread.is_alive():
            self.sup.request_stop('cancel', force=True)
            self.thread.join(15)
        for line in self.b.fake_calls():
            self.assertFalse(alive(line['pid']), 'a role session outlived the supervisor')

    def mode(self):
        return self.b.state.snapshot()['mode']

    def cycles_done(self, more=2):
        """Wait for `more` further cycles (the scheduler is called once per cycle that reaches admission)."""
        target = len(self.sched.calls) + more
        self.until(lambda: len(self.sched.calls) >= target, what='%d more cycles' % more)


class Flow(LoopCase):
    def test_two_cards_progress_concurrently(self):
        self.in_progress(12)
        self.in_review(13)
        self.b.plans({'report': 'implementor-ok', 'post': False, 'sleep': 6},
                     {'report': 'reviewer-ok', 'post': False})
        self.start()
        self.until(lambda: self.b.note(13).get('last_review'), what="card 13's review")
        self.assertIn(12, self.b.state.snapshot()['active'], "card 12's slow implementor must still be running")
        self.assertIsNone(self.b.note(12).get('pr'))
        self.until(lambda: self.b.note(12).get('pr') == 12, what="card 12's implementor")
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_ready_to_clean_review_with_fake_roles(self):
        self.b.plans({'report': 'implementor-ok'}, {'report': 'reviewer-ok'})
        self.start()
        review = self.until(lambda: self.b.note().get('last_review'), what='the clean review')
        self.assertEqual((review['critical'], review['important'], review['findings']), (0, 0, []))
        self.assertEqual(self.b.card()['state'], 'in_review')
        self.assertEqual(self.b.note()['pr'], 12)
        self.until(lambda: not self.b.state.snapshot()['active'], what='the card to settle')
        roles = [c['argv'][c['argv'].index('--agent') + 1] for c in self.b.fake_calls(2)]
        self.assertEqual(roles, ['fleet-board:implementor', 'fleet-board:reviewer'])
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_candidates_are_annotated_and_merge_goes_to_the_lane(self):
        self.b.seed(13, 'in_review')
        self.b.seed(14, 'ready')
        self.b.put_note({'deps_commented': ['acme/toy#5']}, 14)
        started = []

        class Lane:
            def start(self, row):
                started.append(row['number'])

            def poll(self):
                return None

        self.sup.merge_lane = Lane()
        self.rows = lambda: [
            dc.candidate('merge', number=13, state='in_review', declared_paths=['m']),
            dc.candidate('wait', number=14, state='ready', waiting_on=['acme/toy#5'], declared_paths=['w'])]
        self.start()
        self.cycles_done(1)
        rows, kw = self.sched.calls[-1]
        by = {r['number']: r for r in rows}
        self.assertIn(13, by, 'a merge row is offered to the scheduler')
        self.assertEqual(by[14]['provider'], 'scripts')
        self.assertEqual(by[14]['deps_commented'], ['acme/toy#5'])
        self.assertIs(kw['lane_free'], True)
        self.assertEqual(started, [13])
        self.assertEqual(self.b.comments(14), [], 'an unchanged dependency list is not commented again')

    def test_a_fetch_error_keeps_running(self):
        self.rows = lambda: None
        original = self.fetch
        self.fetch = lambda root, run=None, now=None: candidates.Batch([], None, 'tick-plan.sh timed out')
        self.sup.fetch = self.fetch
        self.start()
        self.until(lambda: any(e['type'] == 'fetch_failed' for e in self.b.state.events), what='the fetch event')
        self.assertEqual(self.mode(), 'running')
        self.sup.fetch = original
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)


class Controls(LoopCase):
    def test_pause_admits_nothing_and_resume_continues(self):
        self.rows = lambda: []
        self.b.plans({'report': 'implementor-ok'})
        self.start()
        self.cycles_done(1)
        reply = self.sup.handle({'command': 'pause', 'reason': 'by test'})
        self.assertEqual(reply['mode'], 'paused')
        self.assertEqual(self.b.state.snapshot()['pause_reason'], 'by test')
        self.rows = None
        self.sup.wake('test')
        time.sleep(1.5)
        self.assertEqual(self.count(), 0, 'a paused supervisor admitted a card')
        self.assertEqual(self.b.card()['state'], 'ready')
        reply = self.sup.handle({'command': 'resume'})
        self.assertEqual(reply['mode'], 'running')
        self.until(lambda: self.b.note().get('pr') == 12, what='the card to progress after resume')
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_a_pause_during_a_slow_begin_launches_nothing_more(self):
        self.add_card(13)
        gate, entered, original = threading.Event(), threading.Event(), self.b.driver.begin
        calls = []

        def slow_begin(row):
            calls.append(row['number'])
            if len(calls) == 1:
                entered.set()
                gate.wait(20)
            return original(row)

        self.b.driver.begin = slow_begin
        self.b.plans({'report': 'implementor-ok', 'sleep': 1})
        self.start()
        self.assertTrue(entered.wait(20), 'the first begin never started')
        reply = self.sup.handle({'command': 'pause'})
        self.assertTrue(reply.get('queued'), reply)
        gate.set()
        self.until(lambda: self.mode() == 'paused', what='the queued pause to apply')
        time.sleep(1.0)
        self.assertEqual(len(calls), 1, 'a row was begun after the pause was acknowledged')
        self.assertEqual(self.count(), 1)
        self.assertEqual(self.b.card(13)['state'], 'ready')

    def test_stop_drain_waits(self):
        self.add_card(13)
        self.b.plans({'report': 'implementor-ok', 'sleep': 3})
        self.rows = lambda: [dc.candidate('start', number=12, branch=BRANCH[12], worktree=self.b.worktree,
                                          declared_paths=['a'])] if self.b.card(12)['state'] == 'ready' else []
        self.start()
        self.until(lambda: 12 in self.b.state.snapshot()['active'], what='the implementor to start')
        before = self.b.state.revision
        reply = self.sup.handle({'command': 'stop', 'mode': 'drain'})
        self.assertEqual(reply, {'stopping': True, 'mode': 'drain'})
        self.assertEqual(self.mode(), 'stopping', 'stop must show at once')
        self.assertGreater(self.b.state.revision, before)
        self.rows = None
        self.sup.wake('test')
        time.sleep(1.0)
        self.assertTrue(self.thread.is_alive(), 'a drain must wait for the running session')
        self.assertEqual(self.finished(), 0)
        self.assertEqual(self.b.note(12).get('pr'), 12, 'the drained session was reconciled')
        self.assertEqual(self.b.card(13)['state'], 'ready', 'nothing new was admitted while draining')
        self.assertEqual(self.count(), 1)

    def test_resume_during_a_drain_does_not_reopen_admissions(self):
        self.b.plans({'report': 'implementor-ok', 'sleep': 3})
        self.start()
        self.until(lambda: 12 in self.b.state.snapshot()['active'], what='the implementor to start')
        self.sup.handle({'command': 'stop', 'mode': 'drain'})
        with self.assertRaises(errors.Invalid):
            self.sup.handle({'command': 'resume'})
        self.assertEqual(self.mode(), 'stopping')
        self.assertEqual(self.sup.handle({'command': 'pause'})['mode'], 'stopping')
        self.assertEqual(self.mode(), 'stopping')
        self.assertEqual(self.finished(), 0)

    def test_stop_and_status_do_not_wait_for_a_busy_loop(self):
        self.fetch_gate = threading.Event()
        self.start()
        self.until(lambda: self.fetches >= 1, what='the loop to block in fetch')
        began = time.monotonic()
        reply = self.sup.handle({'command': 'pause'})
        self.assertLess(time.monotonic() - began, 3, 'the service thread waited on a busy loop')
        self.assertTrue(reply.get('queued'), reply)
        began = time.monotonic()
        self.b.state.snapshot()
        self.assertEqual(self.sup.handle({'command': 'stop', 'mode': 'cancel'})['mode'], 'cancel')
        self.assertLess(time.monotonic() - began, 1)
        self.assertEqual(self.mode(), 'stopping', 'stop applies at once even while the loop is busy')
        self.fetch_gate.set()
        self.assertEqual(self.finished(), 0)
        self.assertEqual(self.mode(), 'stopping', 'the queued pause must not overwrite stopping')

    def test_stop_cancel_returns_cards_to_their_column(self):
        self.b.plans({'report': 'implementor-ok', 'sleep': 30})
        self.start()
        self.until(lambda: self.b.fake_calls(1), what='the implementor to launch')
        self.assertEqual(self.b.card()['state'], 'in_progress')
        self.assertEqual(self.sup.handle({'command': 'stop', 'mode': 'cancel'})['mode'], 'cancel')
        began = time.monotonic()
        self.assertEqual(self.finished(), 0)
        self.assertLess(time.monotonic() - began, 15)
        self.assertEqual(self.b.card()['state'], 'ready')
        note = self.b.note()
        self.assertEqual(note['cancelled']['action'], 'start')
        self.assertIn('at', note['cancelled'])
        self.assertIsNone(note.get('pr'))
        self.assertEqual(note['action_failures'], 0)
        self.assertEqual(self.b.state.snapshot()['active'], {})

    def test_sigint_twice_forces(self):
        self.b.config['supervisor']['shutdown_grace_seconds'] = 30
        self.b.config['supervisor']['attempt_timeout_seconds'] = 7200
        self.b.plans({'report': 'implementor-ok', 'sleep': 60, 'ignore_term': True})
        self.start()
        self.until(lambda: 12 in self.b.state.snapshot()['active'], what='the implementor to start')
        self.until(lambda: self.b.fake_calls(1), what='the fake role to launch')
        self.sup.on_signal(signal.SIGINT)
        self.assertEqual(self.mode(), 'stopping')
        time.sleep(1.0)
        self.assertTrue(self.thread.is_alive(), 'the first SIGINT waits out the grace for a TERM-ignoring role')
        began = time.monotonic()
        self.sup.on_signal(signal.SIGINT)
        self.assertEqual(self.finished(15), 0)
        self.assertLess(time.monotonic() - began, 12, 'the second SIGINT must skip the grace')

    def test_sigterm_and_sighup_cancel(self):
        for number in (signal.SIGTERM, signal.SIGHUP):
            with self.subTest(signal=number):
                self.sup._stop_mode = None
                self.b.state.mode = 'running'
                self.sup.on_signal(number)
                self.assertEqual((self.sup._stop_mode, self.mode()), ('cancel', 'stopping'))

    def test_max_hours_drains(self):
        self.rows = lambda: []
        self.start()
        self.cycles_done(1)
        self.mono_skew = 8 * 3600 + 5
        self.sup.wake('test')
        self.assertEqual(self.finished(), 0)
        self.assertEqual(self.mode(), 'stopping')

    def test_service_wiring(self):
        svc = service.Service(self.b.root, self.b.state, self.sup.handle, peer_resolver=lambda _peer: 'me',
                              run_lock_path=str(self.dir / 'run.lock'))
        self.rows = lambda: []
        self.start()
        self.cycles_done(1)

        def ask(**request):
            reply = svc.handle_request_envelope(request, peer=object())
            self.assertTrue(reply['ok'], reply)
            return reply['result']

        status = ask(command='status')
        pause = ask(command='pause', request_id='r1', expected_revision=status['revision'])
        self.assertEqual(pause['mode'], 'paused')
        status = ask(command='status')
        self.assertEqual((status['mode'], pause['revision']), ('paused', status['revision']))
        stop = ask(command='stop', mode='drain', request_id='r2', expected_revision=status['revision'])
        self.assertEqual(stop, {'stopping': True, 'mode': 'drain'})
        self.assertEqual(ask(command='status')['mode'], 'stopping')
        self.assertEqual(self.finished(), 0)


class Cycle(LoopCase):
    def test_invalid_config_pauses(self):
        self.b.plans({'report': 'implementor-ok', 'sleep': 3})
        self.start()
        self.until(lambda: 12 in self.b.state.snapshot()['active'], what='the implementor to start')
        self.bad_config = 'limits.concurrency must be a positive integer'
        self.sup.wake('test')
        snap = self.until(lambda: self.b.state.snapshot() if self.mode() == 'paused' else None, what='the pause')
        self.assertIn('limits.concurrency must be a positive integer', snap['pause_reason'])
        self.assertIn(12, snap['active'], 'a running session continues under an invalid config')
        self.until(lambda: self.b.note().get('pr') == 12, what='the running session to finish while paused')
        self.bad_config = None
        self.sup.wake('test')
        self.until(lambda: self.mode() == 'running', what='the config pause to lift once the config is valid')
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_rate_limit_holds_admissions_until_reset(self):
        self.b.config['limits']['rate_limit_margin'] = 5
        self.rate = self.clock() + 3600
        self.b.plans({'report': 'implementor-ok'})
        self.start()
        self.until(lambda: self.fetches >= 1, what='the first fetch')
        self.sup.wake('test')
        time.sleep(0.5)
        self.assertEqual(self.fetches, 1, 'no fetch while held')
        self.assertEqual(self.count(), 0)
        self.skew = 3602
        self.sup.wake('test')
        time.sleep(0.5)
        self.assertEqual((self.fetches, self.count()), (1, 0), 'the margin after the reset still holds')
        self.skew = 3606
        self.rate = None
        self.sup.wake('test')
        self.until(lambda: self.b.note().get('pr') == 12, what='the card to start after the reset')
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_a_failing_action_does_not_recycle_before_the_timer(self):
        self.b.seed(12, 'in_review')
        self.b.gh_result = dc.fail_with('boom')
        self.rows = lambda: [dc.candidate('mark_ready', number=12, state='in_review', worktree=self.b.worktree,
                                          declared_paths=['a'])]
        self.start()
        self.until(lambda: any(e['type'] == 'action_failed' for e in self.b.state.events), what='the failure')
        time.sleep(0.6)
        self.assertFalse(self.sup._want_cycle, 'a no-progress action asked for an immediate re-cycle')
        self.assertLessEqual(self.fetches, 2, 'a no-progress action re-planned in a loop (%d fetches)' % self.fetches)
        self.until(lambda: self.fetches >= 2, what='the timer cycle')

    def test_a_scheduler_stop_reason_pauses_once_and_lifts_when_it_clears(self):
        self.rows = lambda: []
        self.b.config['limits']['concurrency'] = 0
        self.start()
        snap = self.until(lambda: self.b.state.snapshot() if self.mode() == 'paused' else None, what='the pause')
        self.assertEqual(snap['pause_reason'], 'invalid limits')
        self.cycles_done(2)
        after = self.b.state.snapshot()
        self.assertEqual((after['mode'], after['revision']), ('paused', snap['revision']),
                         'consecutive stop_reason cycles must not flip the mode or the revision')
        self.cycles_done(1)
        self.assertEqual(self.b.state.revision, snap['revision'])
        self.b.config['limits']['concurrency'] = 2
        self.sup.wake('test')
        self.until(lambda: self.mode() == 'running', what='the pause to lift once the scheduler is satisfied')
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_rate_limit_beyond_the_cap_pauses(self):
        self.rate = self.clock() + 7200
        self.start()
        snap = self.until(lambda: self.b.state.snapshot() if self.mode() == 'paused' else None, what='the pause')
        self.assertIn('rate limit', snap['pause_reason'])
        self.assertEqual(self.count(), 0)

    def test_provider_failure_backs_off_and_retries(self):
        fail = {'report': '', 'post': False, 'exit': 1, 'is_error': True, 'stderr': 'rate limit exceeded (429)'}
        self.b.plans(fail, fail, {'report': 'implementor-ok'})
        self.start()
        health = self.until(lambda: self.b.state.snapshot()['provider_health'].get('claude'), what='the first failure')
        self.assertEqual(health['failures'], 1)
        self.assertLessEqual(health['until'] - self.clock(), 1.5)
        self.assertEqual(self.b.note().get('action_failures'), 0, 'a provider failure does not charge the card')
        time.sleep(0.4)
        self.assertEqual(self.count(), 1, 'no retry before the backoff ends')
        health = self.until(lambda: (self.b.state.snapshot()['provider_health'].get('claude') or {}).get('failures') == 2
                            and self.b.state.snapshot()['provider_health']['claude'], what='the second failure')
        self.assertGreater(health['until'] - self.clock(), 1.2, 'the backoff doubles')
        self.assertLessEqual(health['until'] - self.clock(), 2.5)
        self.until(lambda: self.b.note().get('pr') == 12, what='the retry to succeed')
        self.assertEqual(self.count(), 3)
        self.until(lambda: 'claude' not in self.b.state.snapshot()['provider_health'], what='health to clear')
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_lowered_concurrency_cancels_nothing(self):
        for number in (12, 13):
            self.in_progress(number)
        self.add_card(14)
        self.rows = self.implement_plan
        self.b.plans({'report': 'implementor-ok', 'post': False, 'sleep': 3},
                     {'report': 'implementor-ok', 'post': False, 'sleep': 9},
                     {'report': 'implementor-ok', 'post': False})
        self.start()
        self.until(lambda: len(self.b.state.snapshot()['active']) == 2, what='two running sessions')
        self.b.config['limits']['concurrency'] = 1
        self.sup.wake('test')
        self.cycles_done(1)
        self.assertEqual(len(self.b.state.snapshot()['active']), 2, 'lowering the cap cancelled a session')
        self.assertEqual(self.count(), 2, 'nothing new is admitted above the cap')
        self.until(lambda: len(self.b.state.snapshot()['active']) == 1, what='the first session to end')
        self.cycles_done(2)
        self.assertEqual(self.count(), 2, 'one running action fills a cap of one')
        self.until(lambda: self.count() == 3, what='card 14 once nothing runs')
        self.until(lambda: self.b.note(14).get('pr') == 12, what='card 14 to finish')
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_no_session_outlives_the_supervisor(self):
        self.b.plans({'report': 'implementor-ok', 'sleep': 60, 'spawn_child': True, 'child_ignore_term': True})
        self.start()
        self.until(lambda: self.b.fake_calls(1) and (self.b.fake / '1.child').exists(), what='the role and its child')
        pid = self.b.fake_calls(1)[0]['pid']
        child = int((self.b.fake / '1.child').read_text())
        self.sup.request_stop('cancel')
        self.assertEqual(self.finished(), 0)
        self.assertFalse(alive(pid))
        self.assertFalse(alive(child), 'a child of the role survived the cancel')

    def test_a_crash_still_reaps_the_sessions(self):
        self.b.plans({'report': 'implementor-ok', 'sleep': 60, 'spawn_child': True})
        self.start()
        self.until(lambda: self.b.fake_calls(1) and (self.b.fake / '1.child').exists(), what='the role and its child')
        pid = self.b.fake_calls(1)[0]['pid']
        child = int((self.b.fake / '1.child').read_text())

        class Boom(BaseException):
            pass

        self.fetch_raises = Boom()
        self.sup.wake('test')
        self.thread.join(20)
        self.assertIsInstance(self.crash, Boom)
        self.crash = None
        self.assertFalse(alive(pid))
        self.assertFalse(alive(child))


class Failures(LoopCase):
    def test_an_exception_from_finish_counts_once_and_does_not_recycle_at_once(self):
        self.b.config['supervisor']['reconcile_interval_seconds'] = 60
        self.b.plans({'report': 'implementor-ok', 'post': False, 'sleep': 1.5}, {'report': 'implementor-ok'})

        def boom(action, result, allow_redispatch=True):
            raise TypeError('bad report shape\nsecond line')

        self.b.driver.finish = boom
        self.start()
        self.until(lambda: self.b.note().get('action_failures') == 1, what='the exception to be counted')
        self.assertEqual(self.b.note()['last_action_error'], 'TypeError: bad report shape')
        cycles = len(self.sched.calls)
        time.sleep(1.5)
        self.assertEqual((self.count(), len(self.sched.calls)), (1, cycles),
                         'a finish that raised must not wake an immediate second cycle')
        self.assertEqual(self.b.note()['action_failures'], 1)
        self.assertEqual(self.b.state.snapshot()['active'], {})

    def test_an_exception_from_begin_counts_the_card(self):
        def boom(row):
            raise TypeError('begin broke')

        self.b.driver.begin = boom
        self.b.config['supervisor']['reconcile_interval_seconds'] = 60
        self.start()
        self.until(lambda: self.b.note().get('action_failures') == 1, what='the exception to be counted')
        self.assertEqual(self.b.note()['last_action_error'], 'TypeError: begin broke')

    def test_an_exception_of_a_record_epic_never_counts_on_the_card(self):
        # a Done card's action_failures limit would move it to Blocked: a record counts on its epic only
        self.sup._count_exception(12, 'record_epic', TypeError('record broke'))
        self.assertFalse(self.b.note().get('action_failures'))
        failed = [e for e in self.b.state.events if e['type'] == 'action_failed']
        self.assertEqual([e['payload'].get('action') for e in failed], ['record_epic'])
        self.sup._count_exception(12, 'start', TypeError('start broke'))
        self.assertEqual(self.b.note().get('action_failures'), 1, 'any other action still counts')

    def test_a_cancelled_record_epic_neither_notes_nor_moves_the_card(self):
        from supervisor.state import Action
        calls = []
        real = self.sup.run_script

        def spy(root, name, *args, **kw):
            calls.append((name,) + tuple(str(a) for a in args))
            return real(root, name, *args, **kw)

        self.sup.run_script = spy
        self.sup._note_cancelled(Action(card=12, action='record_epic', column='done', role='architect',
                                        provider='claude', paths=[], started_at=0.0, started_mono=0.0, epic=1))
        self.assertEqual(calls, [], 'a record never writes the Done card')
        self.assertIsNone(self.b.note().get('cancelled'))
        self.sup._note_cancelled(Action(card=12, action='start', column='ready', role='implementor',
                                        provider='claude', paths=[], started_at=0.0, started_mono=0.0))
        self.assertEqual(self.b.note()['cancelled']['action'], 'start', 'any other action is still noted')

    def test_the_signal_handler_never_touches_the_wake_event(self):
        self.sup._wake = mock.Mock()
        self.sup.on_signal(signal.SIGTERM)
        self.sup._wake.set.assert_not_called()
        self.sup.on_signal(signal.SIGINT)
        self.sup.on_signal(signal.SIGINT)
        self.sup._wake.set.assert_not_called()
        self.assertEqual((self.sup._stop_mode, self.sup._force), ('cancel', True))

    def test_a_signal_stops_the_running_loop(self):
        self.rows = lambda: []
        self.start()
        self.cycles_done(1)
        self.sup.on_signal(signal.SIGTERM)
        self.assertEqual(self.finished(5), 0)

    def test_a_paused_supervisor_still_redispatches_once_after_a_first_rejection(self):
        self.b.plans({'report': 'no-verified', 'sleep': 2}, {'report': 'implementor-ok'})
        self.start()
        self.until(lambda: 12 in self.b.state.snapshot()['active'], what='the implementor to start')
        self.sup.handle({'command': 'pause'})
        self.until(lambda: self.mode() == 'paused', what='the pause')
        self.until(lambda: self.count() == 2, timeout=15, what='the re-dispatch after the first rejection')
        self.until(lambda: self.b.note().get('pr') == 12, what='the second report to be accepted')
        self.assertEqual(self.b.note().get('action_failures') or 0, 0)


class ServiceClose(unittest.TestCase):
    def test_close_waits_for_a_connection_accepted_just_before_shutdown(self):
        from supervisor.state import State
        base = BASE / 'close'
        base.mkdir()
        done = threading.Event()

        def handler(command):
            time.sleep(0.6)
            done.set()
            return {'ok': True}

        state = State('run-close')
        with mock.patch.dict(os.environ, {'FLEET_BOARD_LOG_DIR': str(base / 'logs')}):
            svc = service.Service(base, state, handler, peer_resolver=lambda _peer: 'me',
                                  run_lock_path=str(base / 'run.lock'))
            ack = svc.serve()
            if not ack.get('owner'):
                self.skipTest('sandbox denies the supervisor socket')
            self.addCleanup(svc.close)
            original = svc._track_thread

            def slow_track(thread):
                time.sleep(0.3)
                original(thread)

            svc._track_thread = slow_track
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.settimeout(10)
            client.connect(svc.socket_path)
            client.sendall(json.dumps({'command': 'pause', 'request_id': 'x', 'expected_revision': 0}).encode())
            time.sleep(0.1)
            svc.close()
            self.assertTrue(done.is_set(), 'close() returned while a just-accepted connection was still being served')
            reply = json.loads(client.recv(65536))
            client.close()
            self.assertTrue(reply['ok'], reply)


class StopAndReap(LoopCase):
    def test_a_signal_landing_inside_request_stop_never_downgrades_cancel_to_drain(self):
        order = []

        class Racy(loop.Supervisor):
            """A signal handler that runs right before request_stop stores its mode."""
            injected = False

            @property
            def _stop_mode(self):
                return self.__dict__.get('_mode')

            @_stop_mode.setter
            def _stop_mode(self, value):
                if value == 'drain' and not Racy.injected:
                    Racy.injected = True
                    self.on_signal(signal.SIGTERM)
                order.append(value)
                self.__dict__['_mode'] = value

        sup = Racy(self.b.root, config_loader=self.load, state=self.b.state, driver=self.b.driver,
                   scheduler=self.sched, fetch=self.fetch, clock=self.clock, mono=self.mono, run=self.b.run)
        sup.request_stop('drain')
        self.assertTrue(Racy.injected, 'the race was not provoked')
        self.assertEqual(sup._stop_mode, 'cancel')

    def test_a_drain_never_replaces_a_cancel_and_the_effective_mode_is_reported(self):
        self.assertEqual(self.sup.request_stop('cancel'), 'cancel')
        self.assertEqual(self.sup.request_stop('drain'), 'cancel')

    def test_reap_that_gives_up_still_writes_a_ledger_line_with_unknown_counts(self):
        from supervisor import state, usage

        class Stuck:
            def cancel(self, grace):
                pass

            def poll(self):
                return None

        action = state.Action(card=12, action='start', column='ready', role='implementor', provider='claude',
                              paths=[], started_at=time.time(), started_mono=time.monotonic(), session=Stuck())
        self.b.state.begin(action)
        with mock.patch.object(loop, 'REAP_WAIT', 0.2):
            self.sup._reap()
        lines, skipped = usage.read(self.b.root)
        self.assertEqual((len(lines), skipped), (1, 0))
        line = lines[0]
        self.assertEqual((line['card'], line['action'], line['column'], line['role'], line['run_id']),
                         (12, 'start', 'ready', 'implementor', self.b.state.run_id))
        for key in usage.COUNTS:
            self.assertIsNone(line[key], key)
        self.assertTrue(self.b.state.run_tokens['partial'])


class Markers(LoopCase):
    """The supervisor owns each card's active marker: it names the session's process group while the session
    runs and is gone once the action ends, however it ends, so a fresh start finds nothing."""

    def marker(self, n=12):
        path = self.b.root / '.fleet-board' / 'active' / str(n)
        try:
            return json.loads(path.read_text())
        except (OSError, ValueError):
            return None

    def test_markers_end_with_their_action_and_a_fresh_start_finds_nothing(self):
        self.in_review(12)
        self.b.plans({'post': False, 'no_result': True, 'sleep': 1.5, 'exit': 1}, {'post': False, 'sleep': 30})
        self.start()
        first = self.until(lambda: self.marker(), what='the reviewer marker')
        pid = self.b.fake_calls(1)[0]['pid']
        self.assertEqual(first['pgid'], pid, 'the marker names the session process group')
        self.assertEqual(first['supervisor_pid'], os.getpid())
        # the first review ends without a report: the action fails and the marker goes with it
        self.until(lambda: self.b.note().get('action_failures') == 1, what='the failed review')
        self.until(lambda: self.marker() is None or self.marker()['pgid'] != pid, what='the marker to go')
        # the second review is cancelled with stop --cancel
        second = self.until(lambda: len(self.b.fake_calls(2)) >= 2 and self.marker(), what='the second review')
        self.assertNotEqual(second['pgid'], pid)
        self.assertEqual(self.sup.handle({'command': 'stop', 'mode': 'cancel'})['mode'], 'cancel')
        self.assertEqual(self.finished(), 0)
        self.assertIsNone(self.marker(), 'a cancelled action leaves no marker')
        self.assertEqual(self.b.card()['state'], 'in_review')
        with mock.patch.dict(os.environ, {'FLEET_BOARD_USER': 'fleet-bot'}):
            self.assertEqual(stuck.find(self.b.root), [])
            self.assertEqual(self.fresh_start(), 0)

    def fresh_start(self):
        class FakeSupervisor:
            def __init__(self, root, **kw):
                self.ignored = {}
                self.on_signal = lambda *a: None

            def handle(self, command):
                return {}

            def run(self):
                return 0

        class FakeService:
            def __init__(self, *a, **kw):
                self.startup = 'done'

            def serve(self):
                return {'owner': True}

            def close(self):
                pass

        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(cli.loop, 'Supervisor', FakeSupervisor), mock.patch.object(cli, 'Service', FakeService):
            rc = cli.main(['start'], env=dict(os.environ, FLEET_BOARD_DOMAIN=str(self.b.root)), stdout=out,
                          stderr=err)
        self.assertEqual(err.getvalue(), '')
        return rc

    def test_a_marker_that_names_another_group_is_left_alone(self):
        self.in_review(12)
        self.b.plans({'post': False, 'no_result': True, 'sleep': 1.5, 'exit': 1}, {'post': False, 'sleep': 30})
        self.start()
        self.until(lambda: self.marker(), what='the reviewer marker')
        path = self.b.root / '.fleet-board' / 'active' / '12'
        path.write_text(json.dumps({'pgid': 999999, 'supervisor_pid': 1}))
        self.until(lambda: self.b.note().get('action_failures') == 1, what='the failed review')
        self.assertEqual(self.marker(), {'pgid': 999999, 'supervisor_pid': 1})
        self.sup.request_stop('cancel', force=True)
        self.finished()

    def test_reap_removes_the_marker_of_a_session_it_ended(self):
        self.in_review(12)
        self.b.plans({'post': False, 'sleep': 30})
        self.start()
        self.until(lambda: self.marker(), what='the reviewer marker')
        pid = self.b.fake_calls(1)[0]['pid']

        class Boom(BaseException):
            pass

        self.fetch_raises = Boom()          # the loop crashes: only _reap ends the session
        self.sup.wake('test')
        self.thread.join(20)
        self.assertIsInstance(self.crash, Boom)
        self.crash = None
        self.assertFalse(alive(pid))
        self.assertIsNone(self.marker(), 'the reaped session left its marker')

    def test_reap_keeps_the_marker_of_a_session_it_gave_up_on_while_its_group_lives(self):
        from supervisor import markers, state
        proc = subprocess.Popen(['sleep', '60'], start_new_session=True)
        self.addCleanup(proc.wait)

        def kill():
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
        self.addCleanup(kill)

        class Stuck:
            def cancel(self, grace):
                pass

            def poll(self):
                return None

        action = state.Action(card=12, action='review', column='in_review', role='reviewer', provider='claude',
                              paths=[], started_at=time.time(), started_mono=time.monotonic(), session=Stuck())
        self.b.state.begin(action)
        path = markers.write(self.b.root, '.fleet-board', 12, proc.pid)
        action.marker, action.pgid = path, proc.pid
        with mock.patch.object(loop, 'REAP_WAIT', 0.2):
            self.sup._reap()
        self.assertEqual(self.marker()['pgid'], proc.pid, 'a live group keeps its marker (a live orphan)')
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        self.b.state.end(12)
        self.assertIsNone(self.marker())



class SessionEnd(LoopCase):
    def lane(self):
        started = []
        test = self

        class Lane:
            def start(self, row):
                started.append((row['number'], list(test.order)))

            def poll(self):
                return None

        self.sup.merge_lane = Lane()
        return started

    def review_running(self):
        """Card 12 in review with its reviewer session running and no board-wide pass due for a long while."""
        self.in_review(12)
        self.b.plans({'report': 'reviewer-ok'})
        self.sup.config = self.b.config
        self.sup._begin(dc.candidate('review', round=1, number=12, branch=BRANCH[12], worktree=self.b.worktree,
                                     state='in_review', declared_paths=['p12'], pr=34, provider='claude'))
        self.sup._want_cycle = False
        self.sup._next_cycle = self.mono() + 3600
        self.assertIn(12, self.b.state.snapshot()['active'])

    def test_a_reviewer_that_ends_clean_starts_the_merge_after_a_single_card_fetch_before_any_board_wide_fetch(self):
        started = self.lane()
        self.card_batch = lambda card: candidates.Batch(
            [dc.candidate('merge', number=card, state='in_review', declared_paths=['p%d' % card])], None, None)
        self.review_running()
        self.start()
        self.until(lambda: started, what='the merge to start')
        self.assertEqual(self.card_fetches, [12])
        self.assertEqual(started[0][0], 12)
        self.assertEqual(started[0][1], ['card'], 'the single-card fetch came first and no board-wide fetch was made')
        rows, kw = self.sched.calls[0]
        self.assertEqual([r['action'] for r in rows], ['merge'], 'the row goes through the scheduler as usual')
        self.assertIn('lane_free', kw)

    def test_a_failed_single_card_fetch_is_recorded_and_the_next_board_wide_pass_still_plans_the_card(self):
        started = self.lane()
        self.card_batch = lambda card: candidates.Batch([], None, 'tick-plan.sh timed out')
        self.rows = lambda: [dc.candidate('merge', number=12, state='in_review', declared_paths=['p12'])]
        self.review_running()
        self.start()
        self.until(lambda: any(e['type'] == 'card_fetch_failed' for e in self.b.state.events),
                   what='the card fetch error')
        self.until(lambda: started, what='the board-wide pass to plan the merge')
        self.assertEqual(started[0][0], 12)
        self.assertEqual(started[0][1], ['card', 'board'], 'the merge came from the board-wide pass, not the failed fetch')
        self.assertEqual(self.mode(), 'running')


class PlanGap(LoopCase):
    """Board-wide passes are paced: no sooner than supervisor.min_plan_gap_seconds, nor than the previous pass's
    own duration, after the previous one ended. Fake time is mono_skew."""

    def gapped(self, gap=30):
        self.b.config['supervisor']['min_plan_gap_seconds'] = gap
        self.rows = lambda: []

    def poke(self, times=1):
        for _ in range(times):
            self.sup.wake('test')
            time.sleep(0.15)

    def test_five_wake_ups_inside_the_gap_run_no_further_board_wide_pass(self):
        self.gapped()
        self.start()
        self.until(lambda: self.fetches == 1 and self.b.state.snapshot().get('last_plan'), what='the first pass')
        self.mono_skew += 5
        self.poke(5)
        self.assertEqual(self.fetches, 1)
        self.mono_skew += 30
        self.poke()
        self.until(lambda: self.fetches == 2, what='the pass once the gap is over')

    def test_a_pass_that_takes_50_seconds_delays_the_next_one_by_50_seconds(self):
        self.gapped()
        inner = self.fetch

        def slow(root, run=None, now=None):
            batch = inner(root, run, now)
            if self.fetches == 1:
                self.mono_skew += 50
            return batch

        self.sup.fetch = slow
        self.start()
        self.until(lambda: self.fetches == 1 and self.b.state.snapshot().get('last_plan'), what='the slow pass')
        self.mono_skew += 40
        self.poke(3)
        self.assertEqual(self.fetches, 1, '40 seconds after a 50 second pass is too soon')
        self.mono_skew += 11
        self.poke()
        self.until(lambda: self.fetches == 2, what='the next pass 51 seconds after the slow one ended')

    def test_a_session_that_ends_inside_the_gap_is_planned_alone_with_no_board_wide_pass(self):
        self.gapped()
        started = []

        class Lane:
            def start(self, row):
                started.append(row['number'])

            def poll(self):
                return None

        self.sup.merge_lane = Lane()
        self.card_batch = lambda card: candidates.Batch(
            [dc.candidate('merge', number=card, state='in_review', declared_paths=['p%d' % card])], None, None)
        self.in_review(12)
        self.b.plans({'report': 'reviewer-ok'})
        self.sup.config = self.b.config
        self.sup._begin(dc.candidate('review', round=1, number=12, branch=BRANCH[12], worktree=self.b.worktree,
                                     state='in_review', declared_paths=['p12'], pr=34, provider='claude'))
        self.start()
        self.until(lambda: self.fetches == 1 and self.b.state.snapshot().get('last_plan'), what='the first pass')
        self.until(lambda: started, what='the merge to start')
        self.assertEqual(self.card_fetches, [12])
        self.assertEqual(self.fetches, 1, 'the session end ran no board-wide pass')

    def test_resume_inside_the_gap_runs_a_board_wide_pass_at_once(self):
        self.gapped()
        self.start()
        self.until(lambda: self.fetches == 1 and self.b.state.snapshot().get('last_plan'), what='the first pass')
        self.sup.handle({'command': 'pause'})
        self.until(lambda: self.mode() == 'paused', what='the pause')
        self.poke(2)
        self.assertEqual(self.fetches, 1)
        self.sup.handle({'command': 'resume'})
        self.until(lambda: self.fetches == 2, what='a pass right after resume')

    def test_the_status_holds_the_last_board_wide_pass_end_and_duration(self):
        self.gapped()
        inner = self.fetch

        def slow(root, run=None, now=None):
            batch = inner(root, run, now)
            self.skew += 7
            self.mono_skew += 7
            return batch

        self.sup.fetch = slow
        self.start()
        self.until(lambda: self.b.state.snapshot().get('last_plan'), what='the pass to be recorded')
        plan = self.b.state.snapshot()['last_plan']
        self.assertEqual(set(plan), {'ended_at', 'seconds'})
        self.assertGreaterEqual(plan['seconds'], 7)
        self.assertLess(plan['seconds'], 9)
        self.assertLessEqual(abs(plan['ended_at'] - self.clock()), 2)


class HomeRepo(LoopCase):
    def test_board_repo_reaches_the_limits_as_home_repo(self):
        self.assertEqual(self.sup._limits(dict(self.b.config, board={'repo': 'acme/toy'}))['home_repo'], 'acme/toy')

    def test_home_repo_reaches_the_reservation(self):
        self.sup.config = dict(self.b.config, board={'repo': 'acme/toy'})
        seen = []
        row = dict(number=12, action='fix', provider='claude', declared_paths=['src/a.py'], actual_paths=[], repo='acme/other')
        with mock.patch.object(self.sup.state, 'reserve', side_effect=lambda n, p, **kw: seen.append(kw) or 99):
            self.sup._begin(row)
        self.assertEqual(seen[0].get('home_repo'), 'acme/toy')
        self.assertEqual(seen[0].get('repo'), 'acme/other')


class ScopeIgnore(LoopCase):
    def test_scope_ignore_reaches_the_scheduler_and_the_reservation(self):
        config = dict(self.b.config, supervisor=dict(SUP, scope_ignore=['plugins/*/.claude-plugin/plugin.json']))
        self.assertEqual(self.sup._limits(config)['scope_ignore'], ['plugins/*/.claude-plugin/plugin.json'])
        self.assertEqual(self.sup._limits(self.b.config)['scope_ignore'], [])
        self.sup.config = config
        seen = []
        row = dict(number=12, action='fix', provider='claude', declared_paths=['src/a.py'],
                   actual_paths=['plugins/fleet-board/.claude-plugin/plugin.json'])
        with mock.patch.object(self.sup.state, 'reserve', side_effect=lambda n, p, **kw: seen.append((p, kw)) or 99):
            self.sup._begin(row)
        self.assertEqual(seen, [(['src/a.py'], {'ignore': ['plugins/*/.claude-plugin/plugin.json'],
                                 'repo': None, 'home_repo': 'acme/toy'})],
                         'the reservation leaves the ignored manifest out and filters the held scopes too')


class WholeRepoScope(LoopCase):
    def test_a_declared_path_that_cleans_to_empty_never_reserves_the_whole_repository(self):
        seen = []
        row = dict(number=12, action='fix', provider='claude', declared_paths=['/', 'src/a.py'], actual_paths=[])
        with mock.patch.object(self.sup.state, 'reserve', side_effect=lambda n, p, **kw: seen.append(p) or 99):
            self.sup._begin(row)
        self.assertEqual(seen, [['src/a.py']], 'a declared "/" is dropped, not reserved as the whole repository')

    def test_a_scheduler_candidate_declaring_slash_does_not_overlap_on_the_whole_repository(self):
        sched = scheduler.Scheduler(clock=lambda: 0)
        cand = {'number': 5, 'action': 'start', 'provider': 'claude', 'declared_paths': ['/', 'src/a.py'],
                'actual_paths': [], 'scope_complete': True, 'priority': 'normal', 'eligible_since': 0,
                'preconditions': {'state': 'ready', 'head_sha': None}}
        out = sched.admit([cand], active=[{'number': 9, 'provider': 'claude', 'paths': ['docs/b']}],
                          limits={'global': 2, 'providers': {'claude': 2}, 'per_card': 1})
        self.assertEqual([x['number'] for x in out['admitted']], [5])
        self.assertEqual([w for w in out['waits'] if ' on /' in w['reason']], [])

    def test_a_slash_on_both_sides_does_not_make_two_cards_overlap(self):
        sched = scheduler.Scheduler(clock=lambda: 0)
        cand = {'number': 5, 'action': 'start', 'provider': 'claude', 'declared_paths': ['/', 'src/a.py'],
                'actual_paths': [], 'scope_complete': True, 'priority': 'normal', 'eligible_since': 0,
                'preconditions': {'state': 'ready', 'head_sha': None}}
        out = sched.admit([cand], active=[{'number': 9, 'provider': 'claude', 'paths': ['/', 'docs/b']}],
                          limits={'global': 2, 'providers': {'claude': 2}, 'per_card': 1})
        self.assertEqual([x['number'] for x in out['admitted']], [5])
        self.assertEqual([w for w in out['waits'] if ' on /' in w['reason']], [])

    def test_a_refused_scope_counts_one_failure_each_time(self):
        row = dict(number=12, action='start', provider='claude', declared_paths=['/abs/path'], actual_paths=[])
        self.sup._begin(row)
        self.assertEqual(self.b.note().get('action_failures'), 1)
        self.assertEqual(self.b.note().get('last_action_error'), 'scope: invalid scope path')
        self.sup._begin(row)
        self.assertEqual(self.b.note().get('action_failures'), 2)


class ReadOnlyScope(LoopCase):
    def test_a_read_only_action_reserves_no_scope(self):
        for action, provider in (('start_review', 'claude'), ('review', 'claude'), ('review_stage', 'claude'),
                                 ('update_branch', 'scripts')):
            reserved, begun = [], []
            row = dict(number=12, action=action, provider=provider, declared_paths=['src/a.py'], actual_paths=[])
            with mock.patch.object(self.sup.state, 'reserve', side_effect=lambda n, p, **kw: reserved.append(n)), \
                    mock.patch.object(self.sup.driver, 'begin', side_effect=lambda r: begun.append(r['number'])):
                self.sup._begin(row)
            self.assertEqual(reserved, [], '%s reserves no scope' % action)
            self.assertEqual(begun, [12], '%s still begins' % action)
            self.assertNotIn(12, self.sup.state.reservations)

    def test_a_writer_still_reserves_its_scope(self):
        reserved = []
        row = dict(number=12, action='fix', provider='claude', declared_paths=['src/a.py'], actual_paths=[])
        with mock.patch.object(self.sup.state, 'reserve', side_effect=lambda n, p, **kw: reserved.append(n) or 99):
            self.sup._begin(row)
        self.assertEqual(reserved, [12])

    def test_active_claims_name_their_action(self):
        from supervisor.state import Action
        self.sup.state.active[77] = Action(card=77, action='review', column='in_review', role='reviewer',
                                           provider='claude', paths=['src/a.py'], started_at=0.0, started_mono=0.0)
        try:
            self.assertEqual(self.sup._active_claims(),
                             [{'number': 77, 'provider': 'claude', 'paths': ['src/a.py'], 'action': 'review',
                              'stage': None}])
        finally:
            self.sup.state.active.pop(77, None)

    def test_a_running_claim_carries_its_epic(self):
        from supervisor.state import Action
        self.sup.state.active[78] = Action(card=78, action='record_epic', column='done', role=None,
                                           provider='claude', paths=[], started_at=0.0, started_mono=0.0, epic=1)
        try:
            self.assertEqual(self.sup._active_claims(),
                             [{'number': 78, 'provider': 'claude', 'paths': [], 'action': 'record_epic',
                              'stage': None, 'epic': 1}])
        finally:
            self.sup.state.active.pop(78, None)


class StackedAncestors(LoopCase):
    """The loop hands a stacked card's ancestors to the scheduler (characterization: the code predates these)."""

    def row(self, number=12, **extra):
        return dict(number=number, action='fix', provider='claude', declared_paths=['src/%d.py' % number],
                    actual_paths=[], **extra)

    def begin(self, row):
        with mock.patch.object(self.sup.driver, 'begin', return_value=mock.Mock(kind='session')):
            self.sup._begin(row)

    def test_a_stacked_row_reserves_with_exempt_and_ancestors_and_a_plain_row_without(self):
        calls = []
        with mock.patch.object(self.sup.state, 'reserve', side_effect=lambda n, p, **kw: calls.append((n, kw))):
            self.begin(self.row(12, stack={'ancestors': [11, 10]}))
            self.begin(self.row(13))
        stacked, plain = calls
        self.assertEqual(stacked[0], 12)
        self.assertEqual(stacked[1]['exempt'], (11, 10))
        self.assertEqual(stacked[1]['ancestors'], (11, 10))
        self.assertEqual(self.sup._claim_ancestors[12], [11, 10])
        self.assertEqual(plain[0], 13)
        self.assertNotIn('exempt', plain[1])
        self.assertNotIn('ancestors', plain[1])
        self.assertNotIn(13, self.sup._claim_ancestors)

    def test_reservations_carry_the_ancestors_and_a_card_without_has_no_ancestors_key(self):
        self.begin(self.row(12, stack={'ancestors': [11, 10]}))
        self.begin(self.row(13))
        held = {r['card']: r for r in self.sup._reservations()}
        self.assertEqual(held[12]['ancestors'], [11, 10])
        self.assertNotIn('ancestors', held[13])

    def test_active_claims_carry_the_ancestors_and_another_card_has_no_ancestors_key(self):
        from supervisor.state import Action
        self.begin(self.row(12, stack={'ancestors': [11, 10]}))
        for n in (12, 77):
            self.sup.state.active[n] = Action(card=n, action='fix', column='in_progress', role='implementor',
                                              provider='claude', paths=['src/a.py'], started_at=0.0,
                                              started_mono=0.0)
        try:
            claims = {c['number']: c for c in self.sup._active_claims()}
        finally:
            self.sup.state.active.pop(12, None)
            self.sup.state.active.pop(77, None)
        self.assertEqual(claims[12]['ancestors'], [11, 10])
        self.assertNotIn('ancestors', claims[77])

    def test_a_next_row_without_stack_ancestors_drops_the_recorded_ancestors(self):
        self.begin(self.row(12, stack={'ancestors': [11, 10]}))
        self.assertEqual({r['card']: r for r in self.sup._reservations()}[12]['ancestors'], [11, 10])
        self.sup.state.release(12)
        self.begin(self.row(12))
        self.assertNotIn(12, self.sup._claim_ancestors)
        self.assertNotIn('ancestors', {r['card']: r for r in self.sup._reservations()}[12])


class PlannedActionsRun(LoopCase):
    HEAD = 'abc1234' + '0' * 33
    RED = [{'name': 'offline-suites (ubuntu-latest)', 'detailsUrl': 'https://github.com/acme/toy/actions/runs/123/job/456'}]

    def test_a_clean_review_with_a_red_check_is_rerun_within_a_tick(self):
        self.in_review(12)
        self.b.put_note({'last_review': {'round': 1, 'sha': self.HEAD, 'critical': 0, 'important': 0}}, 12)

        def rows():
            kw = dict(number=12, state='in_review', branch=BRANCH[12], worktree=self.b.worktree, declared_paths=['p12'],
                      head_sha=self.HEAD, pr=34)
            if self.b.note(12).get('checks_rerun'):
                return [dc.candidate('skip', **kw)]
            return [dc.candidate('rerun_checks', red_checks=self.RED, **kw)]
        self.rows = rows
        self.start()
        self.until(lambda: self.b.note(12).get('checks_rerun'), what='the re-run to be recorded')
        self.assertIn(('run', 'rerun', '123', '--failed', '--repo', 'acme/toy'), self.b.gh_calls)
        self.assertEqual(self.b.note(12)['checks_rerun']['sha'], self.HEAD)
        self.sup.request_stop('drain')
        self.assertEqual(self.finished(), 0)

    def test_a_planned_action_that_is_not_admitted_leaves_an_event_naming_card_action_and_reason(self):
        self.sup.scheduler = self.sched
        self.b.config['limits'] = dict(self.b.config['limits'], concurrency=1)
        self.in_progress(12)
        self.in_review(13)
        self.b.plans({'report': 'implementor-ok', 'post': False, 'sleep': 6})
        self.rows = lambda: [
            dc.candidate('continue_implementor', number=12, state='in_progress', branch=BRANCH[12],
                         worktree=self.b.worktree, declared_paths=['p12']),
            dc.candidate('fix', number=13, state='in_review', branch=BRANCH[13], worktree=self.b.worktree,
                         declared_paths=['p13'])]
        self.start()

        def event():
            return [e for e in list(self.b.state.events)
                    if e['type'] == 'not_admitted' and e['payload'].get('card') == 13]
        found = self.until(event, what='a not_admitted event for card 13')
        self.assertEqual(found[0]['payload'].get('action'), 'fix')
        self.assertEqual(found[0]['payload'].get('reason'), 'global capacity')
        self.sup.request_stop('cancel')
        self.finished()


class TraceUnadmitted(LoopCase):
    def _events(self):
        return [e['payload'] for e in list(self.b.state.events) if e['type'] == 'not_admitted']

    def test_a_card_first_held_leaves_its_event_that_cycle_and_a_repeat_or_a_change_is_counted_once(self):
        rows = [{'number': 13, 'action': 'fix'}]

        def result(reason):
            return {'waits': [{'number': 13, 'reason': reason}], 'attention': []}
        self.sup._trace_unadmitted(rows, result('global capacity'), [])
        self.assertEqual([(e['card'], e['action'], e['reason']) for e in self._events()],
                         [(13, 'fix', 'global capacity')])
        self.sup._trace_unadmitted(rows, result('global capacity'), [])
        self.assertEqual(len(self._events()), 1)
        self.sup._trace_unadmitted(rows, result('provider capacity'), [])
        self.assertEqual([e['reason'] for e in self._events()], ['global capacity', 'provider capacity'])


if __name__ == '__main__':
    # FLEET_TEST_ONLY=<name> runs that one test method (commands.test_case); a name that matches nothing runs none
    only = os.environ.get('FLEET_TEST_ONLY')
    unittest.main(argv=[sys.argv[0]] + (['-k', '*.' + only] if only else []))
