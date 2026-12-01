"""The supervisor loop: one thread that reads the board, admits actions, drives cards, polls role
sessions and answers control commands.

Each cycle reloads the config (an invalid one pauses; running sessions carry on), honours a provider
rate limit, fetches the candidates, annotates them, asks the scheduler which to admit and hands each to
the card driver. Between cycles the loop polls every session without blocking and reconciles the ones that
ended. The service thread never touches the loop's work: `stop` flips State.mode to "stopping" at once,
`pause` and `resume` are queued for the loop (the service waits a bounded time for the answer).
"""
import calendar
import json
import queue
import re
import signal
import tempfile
import threading
import time
from pathlib import Path

from . import candidates, errors, markers, merging, resolver, roles, scopes, scripts, stuck, usage
from . import repos as _repos
from .scheduler import SCOPE_FREE_ACTIONS
from .state import DUPLICATE_ADMISSION, ledger_column

STOP_MODES = ('drain', 'cancel')
CARD_LIMIT_WAIT = 'card token limit reached'
BACKOFF_CAP = 3600
POLL = 0.1            # seconds between session polls while any session runs
IGNORE_RECHECK = 15   # seconds between rechecks of the cards `start --ignore-stuck` leaves alone
REAP_WAIT = 15        # seconds _reap waits for sessions to end before it gives up on them
COMMAND_WAIT = 0.5    # how long the service thread waits for the loop to apply pause or resume
_NAME = re.compile(r'[a-z][a-z0-9_]*')


def config_loader(root, run=scripts.run):
    """A callable returning the merged config for `root`; it raises ValueError(first problem) when invalid."""
    def load():
        result = run(root, 'config.sh', '--dir', str(root), timeout=30)
        if result.timed_out:
            raise ValueError('config.sh timed out')
        if result.rc != 0:
            lines = [line.strip() for line in (result.stderr or '').splitlines() if line.strip()]
            raise ValueError(lines[0] if lines else 'config.sh exited %d' % result.rc)
        try:
            data = json.loads(result.stdout)
        except ValueError:
            raise ValueError('config.sh printed invalid JSON') from None
        if not isinstance(data, dict):
            raise ValueError('config.sh printed no configuration')
        return data
    return load


def row_provider(root, config, row, run=scripts.run, loaded=None):
    """The provider a candidate row runs under: an implementor's comes from the card's own repo. A repo that
    cannot be resolved counts under the home config (the card's action then fails with the reason). `loaded`
    caches the repo configs across the rows of one pass."""
    card_config, repo = None, row.get('repo')
    home = (config.get('board') or {}).get('repo')
    if row.get('action') in resolver.IMPLEMENT and repo and str(repo).lower() != str(home or '').lower():
        loaded = {} if loaded is None else loaded
        if repo not in loaded:
            loaded[repo] = _repos.resolve(root, config, repo, lambda r: config_loader(r, run=run)()).config
        card_config = loaded[repo]
    return resolver.provider_for(config, row, card_config)


def _clean(value):
    return re.sub(r'[\x00-\x1f\x7f]', ' ', str(value))[:300]


def _iso(seconds):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(seconds))


ACTIVE_CLAIM_REASON = 'card already has an active claim'


class Supervisor:
    def __init__(self, root, *, config_loader, state, driver, scheduler, fetch=candidates.fetch,
                 fetch_card=candidates.fetch_card, clock=time.time, mono=time.monotonic, run=scripts.run, merge_lane=None, ignored=None):
        self.root = Path(root)
        self._claim_ancestors = {}   # card -> the cards it is stacked on (a stacked child's ancestors)
        self._claim_repo = {}   # card -> the repo its admitted row named; state keeps paths only
        self.config_loader = config_loader
        self.state = state
        self.driver = driver
        self.scheduler = scheduler
        self.fetch = fetch
        self.fetch_card = fetch_card
        self.clock = clock
        self.mono = mono
        self.run_script = run
        self.merge_lane = merge_lane or merging.MergeLane(self.root, state, run=run, clock=clock, repo=self._repo,
                                                          board_dir=self._board_dir)
        self._ignored_checked = None
        self.ignored = dict(ignored or {})   # stuck cards left alone ({card: column found in}) until resolved
        self.config = None
        self.last_cycle = {}
        self.command_wait = COMMAND_WAIT
        self._lock = threading.RLock()
        self._wake = threading.Event()
        self._inbox = queue.Queue()
        self._want_cycle = True
        self._next_cycle = 0.0
        self._plan_ok_at = 0.0   # mono time before which a board-wide pass is not started (unless forced)
        self._force_plan = False  # a command that changes what may run asks for a pass inside the gap
        self._pass_ended = None   # mono time the last board-wide pass ended, set by _cycle
        self._started = None
        self._stop_mode = None
        self._sigints = 0
        self._force = False
        self._cancel_flag = False   # set first by on_signal and request_stop('cancel'); never cleared
        self._cancel_sent = False
        self._force_sent = False
        self._cancelled = {}
        self._config_error = None
        self._hold_until = None
        self._rate_since = None
        self._last_errors = {}
        self._last_attention = None
        self._warned = set()       # planner warnings already recorded (one that goes away may return)
        self._merger_hold = set()  # cards merged whose after_merge merger has not begun: they keep the merge lane
        self._sched_pause = None   # the pause reason set because the scheduler reported a stop_reason

    # --- the service's side --------------------------------------------------------------------------
    def wake(self, reason='wake'):
        """Ask for a cycle now (a session ended, a command arrived, the config or the board changed)."""
        self._want_cycle = True
        self._wake.set()

    def request_stop(self, mode, force=False):
        """Enter the stopping mode at once. `cancel` sticks (a drain never downgrades it); `force` skips the
        grace period. Returns the effective stop mode."""
        if mode not in STOP_MODES:
            raise errors.Invalid('stop mode must be drain or cancel')
        with self._lock:
            if mode == 'cancel' or force:
                self._cancel_flag = True
            if not self._cancel_flag:
                self._stop_mode = mode
                if self._cancel_flag:   # on_signal ran between the check and the store: cancel wins
                    self._stop_mode = 'cancel'
            else:
                self._stop_mode = 'cancel'
            if force:
                self._force = True
            effective = self._stop_mode
        self.state.stop()
        self._wake.set()
        return effective

    def on_signal(self, signum, _frame=None):
        """SIGINT, SIGTERM and SIGHUP cancel; a second SIGINT also skips the grace period.

        Runs between two bytecodes of the main thread, so it takes no non-reentrant lock (no Event.set, no
        self._lock): it sets plain flags and flips the State (an RLock). The loop acts on them within its
        bounded wait (at most a second)."""
        self._cancel_flag = True   # first: request_stop re-reads it after its own store
        self._stop_mode = 'cancel'
        if signum == signal.SIGINT:
            self._sigints += 1
            if self._sigints >= 2:
                self._force = True
        self.state.stop()

    def handle(self, command):
        """The service's handler. stop applies now; pause and resume are applied by the loop."""
        name = command.get('command')
        if name == 'status':
            return self.state.snapshot()
        if name == 'usage':
            return self._usage(command.get('card'))
        if name == 'stuck':
            return self._stuck()
        if name == 'stop':
            mode = command.get('mode')
            if mode not in STOP_MODES:
                raise errors.Invalid('stop mode must be drain or cancel')
            return {'stopping': True, 'mode': self.request_stop(mode)}
        if name not in ('pause', 'resume'):
            raise errors.Invalid('unsupported command')
        if self.state.mode == 'stopping':
            if name == 'resume':
                raise errors.Invalid('the supervisor is stopping: resume cannot reopen admissions')
            return {'mode': 'stopping', 'revision': self.state.revision}
        done, box = threading.Event(), {}
        self._inbox.put((command, done, box))
        self.wake('command')
        if not done.wait(self.command_wait):
            return {'mode': self.state.mode, 'revision': self.state.revision, 'queued': True}
        if 'error' in box:
            raise box['error']
        return box['result']

    def _repo(self):
        board = (self.config or {}).get('board')
        return board.get('repo') if isinstance(board, dict) else None

    def _board_dir(self):
        board = (self.config or {}).get('board')
        return (board.get('dir') if isinstance(board, dict) else None) or usage.DEFAULT_DIR

    def _stuck(self):
        """Read-only view for the `stuck` command: what a dead supervisor left, excluding this one's live cards."""
        live = sorted(self.state.active)
        try:
            found = stuck.find(self.root, live_cards=live, run=self.run_script)
        except ValueError as exc:
            raise errors.Invalid(str(exc)) from None
        return {'stuck': [item._asdict() for item in found], 'live': live}

    def _usage(self, card=None):
        """Read-only view of the ledger for the `usage` command (the service thread calls this)."""
        try:
            result = usage.view(self.root, self._board_dir(), card=card, run_id=self.state.run_id)
        except ValueError as exc:
            raise errors.Invalid(str(exc)) from None
        if card is None:   # this run's figure comes from the same totals the limit uses
            result['run'] = dict(self.state.snapshot()['run_tokens'])
        return result

    # --- the loop ------------------------------------------------------------------------------------
    def run(self):
        """Run until stopped; returns the exit code. Whatever ends the loop, no session outlives it."""
        self._started = self.mono()
        try:
            while True:
                self._wake.clear()
                self._drain_commands()
                self._apply_stop()
                self._poll()
                self._poll_merge()
                self._check_max_hours()
                if self._stop_mode and not self.state.active:
                    return 0
                now = self.mono()
                if not self._stop_mode and (self._want_cycle or now >= self._next_cycle) \
                        and (self._force_plan or now >= self._plan_ok_at):
                    self._force_plan = False
                    self._pass_ended = None
                    try:
                        self._cycle()
                    except Exception as exc:  # noqa: BLE001 - one bad cycle must not end the supervisor
                        self._error('cycle_failed', '%s: %s' % (type(exc).__name__, exc))
                    self._next_cycle = self.mono() + self._interval()
                    if self._pass_ended is not None:
                        self._next_cycle = max(self._next_cycle, self._plan_ok_at)
                self._wake.wait(self._timeout())
        finally:
            self._reap()

    def _sup(self, key, default):
        value = ((self.config or {}).get('supervisor') or {}).get(key, default)
        return value if isinstance(value, (int, float)) and not isinstance(value, bool) else default

    def _limit(self, key, default):
        value = ((self.config or {}).get('limits') or {}).get(key, default)
        return value if isinstance(value, (int, float)) and not isinstance(value, bool) else default

    def _interval(self):
        return max(0.05, self._sup('reconcile_interval_seconds', 5))

    def _timeout(self):
        if self.state.lane is not None or any(a.session is not None for a in self.state.all_actions()):
            return POLL
        return max(0.01, min(1.0, max(self._next_cycle, self._plan_ok_at) - self.mono()))

    def _error(self, kind, message):
        """Record an error once per distinct message, so a persistent fault does not flood the events."""
        if self._last_errors.get(kind) != message:
            self._last_errors[kind] = message
            self.state.event(kind, message=message)

    # --- commands and stopping -----------------------------------------------------------------------
    def _drain_commands(self):
        while True:
            try:
                command, done, box = self._inbox.get_nowait()
            except queue.Empty:
                return
            try:
                if self.state.mode == 'stopping':
                    if command['command'] == 'resume':
                        raise errors.Invalid('the supervisor is stopping: resume cannot reopen admissions')
                elif command['command'] == 'pause':
                    self.state.pause(command.get('reason') or 'paused by operator')
                else:
                    self._rate_since = None
                    self._force_plan = True
                    self.state.resume()
                box['result'] = {'mode': self.state.mode, 'revision': self.state.revision}
            except Exception as exc:  # noqa: BLE001 - handed back to the service thread
                box['error'] = exc
            self._want_cycle = True
            done.set()

    def _apply_stop(self):
        if self._stop_mode != 'cancel':
            return
        if self._force and not self._force_sent:
            self._force_sent = self._cancel_sent = True
            self._cancel_all(0)
        elif not self._cancel_sent:
            self._cancel_sent = True
            self._cancel_all(self._sup('shutdown_grace_seconds', 30))

    def _cancel_all(self, grace):
        for action in self.state.all_actions():
            if action.session is not None:
                self._cancelled.setdefault(id(action), action)
                action.session.cancel(grace)

    def _check_max_hours(self):
        hours = self._limit('max_hours', 0)
        if hours > 0 and not self._stop_mode and self.mono() - self._started >= hours * 3600:
            self.state.event('max_hours', hours=hours)
            self.request_stop('drain')

    def _reap(self):
        """Last resort on the way out: terminate and reconcile whatever is still running. A session that has
        not ended by the deadline is given up on, and still gets a ledger line (unknown counts)."""
        deadline = time.monotonic() + REAP_WAIT
        for action in self.state.all_actions():
            if action.session is not None:
                action.session.cancel(0)
        while time.monotonic() < deadline:
            running = [a for a in self.state.all_actions() if a.session is not None]
            if not running:
                return
            for action in running:
                result = action.session.poll()
                if result is None:
                    continue
                try:
                    self.driver.finish(action, result, allow_redispatch=False)
                except Exception:  # noqa: BLE001
                    pass
                if action in self.state.actions_for(action.card):
                    self.state.end(action.card, action)
                if not self.state.actions_for(action.card):
                    self.state.release(action.card)
            time.sleep(0.05)
        for action in [a for a in self.state.all_actions() if a.session is not None]:
            self._record_unfinished(action)
            if not markers.group_alive(action.pgid):   # a group still running keeps its marker: a live orphan
                # clear() leaves the marker while a sibling reviewer's group, named in it, still runs
                markers.clear(action.marker, action.pgid, also=[a.pgid for a in self.state.actions_for(action.card)])

    def _record_unfinished(self, action):
        """Tokens are never silently missing: the session was given up on, so its counts are unknown."""
        counts = {key: None for key in usage.COUNTS}
        line = {'run_id': self.state.run_id, 'card': action.card, 'kind': 'card', 'column': ledger_column(action),
                'action': action.action, 'role': action.role, 'provider': action.provider, 'model': None,
                'started_at': _iso(action.started_at), 'ended_at': _iso(self.clock()), 'log': None, **counts}
        try:
            self.state.add_tokens(counts, action.card)
            usage.append(self.root, line, self._board_dir())
        except Exception as exc:  # noqa: BLE001 - best effort on the way out
            self.state.event('warning', card=action.card, message='usage not recorded: %s' % _clean(exc))

    # --- sessions ------------------------------------------------------------------------------------
    def _poll(self):
        for action in self.state.all_actions():
            session = action.session
            if session is None:
                continue
            result = session.poll()
            if result is not None:
                self._ended(action, result)

    def _ended(self, action, result):
        card = action.card
        raised = False
        try:
            outcome = self.driver.finish(action, result,
                                         allow_redispatch=self._stop_mode is None and self.state.mode != 'stopping')
        except Exception as exc:  # noqa: BLE001 - the driver released the card; report, count and carry on
            self._count_exception(card, action.action, exc)
            outcome = None
            raised = True
        if outcome is not None and outcome.redispatch:
            return
        if action in self.state.actions_for(card):
            self.state.end(card, action)
        if not self.state.actions_for(card):
            self.state.release(card)
        if id(action) in self._cancelled and result.cancelled:
            self._note_cancelled(self._cancelled.pop(id(action)))
        elif outcome is not None and outcome.provider_failure:
            self._provider_failed(outcome.provider_failure, result.reason)
        elif result.failure != 'provider':
            self.state.clear_health(action.provider)
        if not raised:   # a finish that raised waits for the timer, like any other failed action
            self._plan_card(card)
            self.wake('session ended')

    # --- the merge lane ------------------------------------------------------------------------------
    def _poll_merge(self):
        try:
            outcome = self.merge_lane.poll()
        except Exception as exc:  # noqa: BLE001 - the lane cannot say how the merge ended
            self.state.pause('merge lane failed: %s' % _clean(exc))
            return
        if outcome is not None:
            self._merge_ended(outcome)

    def _merge_ended(self, outcome):
        """merged and refused go to the merger session; not_attempted (the script's fresh plan skipped the card)
        leaves it in merging to be planned again; anything else pauses the board. While stopping the merger
        or paused the merger is deferred: the planner plans after_merge / merge_refusal for the card once the
        board runs again (after resume, or on the next run)."""
        card, kind, detail = outcome
        self.state.release(card)
        self.state.event('merge_' + kind, card=card, reason=detail.get('reason'))
        if kind == 'verify_failed':
            self.state.pause('main verification failed after merging #%d' % card)
            return
        if kind == 'unclear':
            self.state.pause('merge result unclear for #%d: %s' % (card, _clean(detail.get('reason'))))
            return
        if kind == 'not_attempted':   # nothing merged: no pause, the card stays in merging and is re-planned
            self.wake('merge not attempted')
            return
        if kind == 'merged':
            self._merger_hold.add(card)   # the lane stays held until this card's after_merge merger session ends
            try:
                self.driver.record_ignored_checks(card, detail.get('ignored_checks'))
            except Exception as exc:  # noqa: BLE001 - a malformed entry or a failed note write must not end the loop
                self.state.event('ignored_checks_failed', card=card, message=_clean(exc))
        if self._stop_mode or self.state.mode == 'stopping':
            self.state.event('merger_deferred', card=card, mode=kind, message='stopping')
        elif self.state.mode == 'paused':   # nothing starts while paused: after resume the planner plans it
            self.state.event('merger_deferred', card=card, mode=kind, message='paused')
        elif self._at_capacity():   # the merger counts toward limits.concurrency: the planner plans it later
            self.state.event('merger_deferred', card=card, mode=kind, message='capacity')
        else:
            self._merger_hold.discard(card)
            try:
                self.driver.begin_merger(card, kind, detail)
            except Exception as exc:  # noqa: BLE001
                self._count_exception(card, 'merger', exc)
        self.wake('merge ended')

    def _at_capacity(self):
        config = self.config
        if not isinstance(config, dict):
            return False
        return len(self.state.all_actions()) >= self._limits(config)['global']

    def _lane_free(self, candidate_rows):
        """The merge lane is free when no merge runs and no merged card still has its after_merge merger to
        begin or running (two deploys must not race on one host)."""
        planned = {r.get('number') for r in candidate_rows if r.get('action') == 'after_merge'}
        active = {a.card for a in self.state.all_actions() if a.action == 'after_merge'}
        self._merger_hold &= planned | active   # a card the planner no longer plans a merger for releases it
        return self.state.lane is None and not self._merger_hold and not active

    def _count_exception(self, card, action_name, exc, text=None):
        """An exception that escaped the driver is one no-progress failure of the card (best effort).
        `text` replaces the default `Type: first line` message."""
        first = (str(exc).splitlines() or [''])[0]
        message = re.sub(r'[\x00-\x1f\x7f]', ' ', text if text is not None else '%s: %s' % (type(exc).__name__, first)).strip()[:200]
        self.state.event('action_failed', card=card, action=action_name, error=message)
        if type(card) is not int or card <= 0:
            return
        if action_name == 'record_epic':
            return   # a record counts on its epic, never on the Done card (its limit would block a merged card)
        if isinstance(exc, ValueError) and str(exc) == DUPLICATE_ADMISSION:
            return   # a second admission of a running card: the running action is not at fault
        try:
            got = self.run_script(self.root, 'note.sh', 'get', card)
            note = json.loads(got.stdout) if got.rc == 0 else None
            if not isinstance(note, dict):
                return   # an unknown count must not be overwritten
            count = note.get('action_failures')
            patch = {'action_failures': (count if type(count) is int else 0) + 1, 'last_action_error': message}
            with tempfile.TemporaryDirectory(prefix='fleet-count-') as tmp:
                path = Path(tmp) / 'patch.json'
                path.write_text(json.dumps(patch))
                done = self.run_script(self.root, 'note.sh', 'merge', card, str(path))
            if done.rc != 0:
                self.state.event('warning', card=card, message='failure not counted')
        except Exception as inner:  # noqa: BLE001
            self.state.event('warning', card=card, message='failure not counted: %s' % inner)

    def _provider_failed(self, provider, reason):
        if reason and roles.AUTH_RE.search(reason):
            # an expired or missing login does not heal by waiting: hold admissions until the operator resumes
            if 'claude auth login' not in reason:
                reason = '%s (run `claude auth login`, then resume)' % reason
            failures = (self.state.provider_health.get(provider) or {}).get('failures', 0) + 1
            self.state.set_health(provider, {'reason': reason, 'failures': failures, 'auth': True})
            self.state.pause('%s: %s' % (provider, reason))
            return
        failures = (self.state.provider_health.get(provider) or {}).get('failures', 0) + 1
        delay = min(self._sup('retry_backoff_seconds', 60) * 2 ** (failures - 1), BACKOFF_CAP)
        self.state.set_health(provider, {'until': self.clock() + delay, 'reason': reason, 'failures': failures})

    def _note_cancelled(self, action):
        """A cancelled card goes back to the column it was in when the action began; its marker goes too."""
        card, column = action.card, action.column
        if not self.state.actions_for(card):   # a reviewer of the card that still runs keeps its marker
            markers.clear(action.marker, action.pgid)
        if action.action == 'record_epic':
            return   # a record never writes the Done card's note and never moves it; it is planned again
        try:
            with tempfile.TemporaryDirectory(prefix='fleet-cancel-') as tmp:
                path = Path(tmp) / 'patch.json'
                path.write_text(json.dumps({'cancelled': {'action': action.action, 'at': _iso(self.clock())}}))
                noted = self.run_script(self.root, 'note.sh', 'merge', card, str(path))
            if noted.rc != 0:
                self.state.event('warning', card=card, message='cancel note not written')
            if isinstance(column, str) and _NAME.fullmatch(column):
                moved = self.run_script(self.root, 'board-move.sh', card, column)
                if moved.rc != 0:
                    self.state.event('warning', card=card, message='card not moved back to ' + column)
        except Exception as exc:  # noqa: BLE001
            self.state.event('warning', card=card, message='cancel bookkeeping failed: %s' % exc)

    # --- one cycle -----------------------------------------------------------------------------------
    def _load_config(self):
        try:
            config = self.config_loader()
            if not isinstance(config, dict):
                raise ValueError('configuration is not an object')
        except Exception as exc:  # noqa: BLE001 - any loader failure is an invalid config
            message = (str(exc).splitlines() or [''])[0][:300] or 'invalid configuration'
            previous, self._config_error = self._config_error, message
            if self.state.mode == 'running' or (self.state.mode == 'paused' and self.state.pause_reason == previous):
                if self.state.pause_reason != message:
                    self.state.pause(message)
            return None
        if self._config_error is not None:
            error, self._config_error = self._config_error, None
            if self.state.mode == 'paused' and self.state.pause_reason == error:
                self.state.resume()
        self.config = config
        return config

    def _limits(self, config):
        sup, lim = config.get('supervisor') or {}, config.get('limits') or {}
        return {'global': lim.get('concurrency', 6), 'providers': dict(sup.get('provider_concurrency') or {}),
                'per_card': 1, 'aging_seconds': sup.get('aging_seconds', 900),
                'scope_ignore': list(sup.get('scope_ignore') or []),
                'home_repo': (config.get('board') or {}).get('repo') or '',
                'max_rate_wait': lim.get('rate_limit_max_wait', 3600),
                'rate_limit_wait': {name: health['until'] for name, health in
                                    self.state.provider_health.items() if 'until' in health}}

    def _cycle(self):
        self._want_cycle = False
        config = self._load_config()
        if config is not None and self._sched_pause is not None and self._probe_scheduler(config):
            return
        if config is None or self.state.mode != 'running':
            return
        self.state.set_global_cap(self._limit('concurrency', 6))
        now = self.clock()
        if self._hold_until is not None:
            if now < self._hold_until:
                return
            self._hold_until = None
        if self._token_limit_reached():
            return
        self._refresh_ignored()
        began = self.mono()
        try:
            batch = self.fetch(self.root, self.run_script, self.clock)
        finally:
            self._pass_done(began)
        if batch.error:
            self._error('fetch_failed', batch.error)
            return
        self._last_errors.pop('fetch_failed', None)
        fresh = [w for w in batch.warnings if w not in self._warned]
        self._warned = set(batch.warnings)
        for warning in fresh:
            self.state.event('planner_warning', message=_clean(warning))
        if batch.rate_limit_until is not None:
            return self._rate_limited(batch.rate_limit_until, now)
        self._rate_since = None
        rows, limit_waits = self._prepare(batch.candidates, config, now)
        active = self._active_claims()
        reservations = self._reservations()
        result = self.scheduler.admit(rows, active=active, limits=self._limits(config), reservations=reservations,
                                      now=now, lane_free=self._lane_free(rows))
        if result.get('stop_reason'):
            self._sched_pause = result['stop_reason']
            self.state.pause(result['stop_reason'])
            return
        self.last_cycle = {'admitted': [r.get('number') for r in result['admitted']],
                           'waits': result['waits'] + limit_waits, 'attention': result['attention'],
                           'ignored': result['ignored']}
        holds = self._holds(result, limit_waits)
        self.state.set_holds(holds)
        self.state.set_queue(len(result['admitted']), len(holds))
        for a in result['attention']:
            if self.state.attention.get(str(a.get('number')), {}).get('reason') != a.get('reason'):
                self.state.set_attention(a.get('number'), a.get('reason'))
        attention = sorted((a.get('number'), a.get('reason')) for a in result['attention'])
        if attention != self._last_attention:
            self._last_attention = attention
            if attention:
                self.state.event('attention', cards=[{'number': n, 'reason': r} for n, r in attention])
        self._trace_unadmitted(rows, result, limit_waits)
        for row in result['admitted']:
            # A begin can be slow: apply a pause that arrived meanwhile before launching the next row.
            self._drain_commands()
            if self.state.mode != 'running' or self._stop_mode:
                break
            self._begin(row)

    def _trace_unadmitted(self, rows, result, limit_waits):
        """A planned role or script action that was not admitted this cycle leaves a `not_admitted` event naming the
        card, the action and the reason (once per change), so an ATTENTION badge is never the only trace."""
        actions = {r.get('number'): r.get('action') for r in rows}
        now = {}
        for w in result['waits'] + limit_waits:
            if w.get('reason') != ACTIVE_CLAIM_REASON:
                now[w.get('number')] = w.get('reason')
        for a in result['attention']:
            now[a.get('number')] = a.get('reason')
        before = getattr(self, '_last_unadmitted', {})
        for number, reason in now.items():
            action = actions.get(number)
            if action and before.get(number) != (action, reason):
                self.state.event('not_admitted', card=number, action=action, reason=_clean(reason))
        self._last_unadmitted = {n: (actions.get(n), r) for n, r in now.items()}

    def _pass_done(self, began):
        """A board-wide pass just ended: record it for the status, and hold the next one back for the longer of
        supervisor.min_plan_gap_seconds and this pass's own duration."""
        ended = self.mono()
        seconds = max(0.0, ended - began)
        self._pass_ended = ended
        self._plan_ok_at = ended + max(self._sup('min_plan_gap_seconds', 30), seconds)
        self.state.set_last_plan(self.clock(), round(seconds, 3))

    def _prepare(self, candidate_rows, config, now):
        """The planner's rows as the scheduler takes them: provider resolved, capped and retry-held cards left out
        (the latter reported as limit waits)."""
        capped = self._capped_cards()
        rows, limit_waits, repo_configs = [], [], {}
        for original in candidate_rows:
            if not isinstance(original, dict) or original.get('number') in self.ignored:
                continue
            row = dict(original)
            row['provider'] = row_provider(self.root, config, row, self.run_script, repo_configs)
            if row.get('number') in capped and row['provider'] != 'scripts':
                limit_waits.append({'number': row.get('number'), 'reason': CARD_LIMIT_WAIT, 'source': 'limit'})
                continue
            retry = self._retry_after(row) if row.get('action') == 'merge' else None
            if retry is not None and retry > now:
                limit_waits.append({'number': row.get('number'), 'reason': 'merge retry at %s' % _iso(retry),
                                    'until': retry, 'source': 'limit'})
                continue
            if row.get('action') == 'wait' and row.get('waiting_on'):
                row['deps_commented'] = self._deps_commented(row.get('number'))
            rows.append(row)
        return rows, limit_waits

    def _plan_card(self, card):
        """A role session just ended: plan that one card now (tick-plan.sh --candidates --card) and admit its row
        through the scheduler as usual, instead of waiting for the next board-wide pass. That pass keeps its
        interval and stays the only source of `start`. Any failure is recorded and left to that pass."""
        try:
            self._plan_card_now(card)
        except Exception as exc:  # noqa: BLE001 - the board-wide pass still plans the card
            self._error('card_fetch_failed', '%s: %s' % (type(exc).__name__, _clean(exc)))

    def _plan_card_now(self, card):
        config = self.config
        if not isinstance(config, dict) or self.state.mode != 'running' or self._stop_mode or self._sched_pause:
            return
        now = self.clock()
        if self._hold_until is not None and now < self._hold_until:
            return
        if self._token_limit_reached():
            return
        batch = self.fetch_card(self.root, card, self.run_script, self.clock)
        if batch.error:
            self._error('card_fetch_failed', batch.error)
            return
        self._last_errors.pop('card_fetch_failed', None)
        if batch.rate_limit_until is not None:
            return   # the board-wide pass holds admissions until the reset
        mine = [r for r in batch.candidates
                if isinstance(r, dict) and r.get('number') == card and r.get('action') != 'start']
        rows, _waits = self._prepare(mine, config, now)
        if not rows:
            return
        # _lane_free(rows) would also drop merger holds a one-card plan cannot see; only the board-wide pass does that
        lane_free = (self.state.lane is None and not self._merger_hold
                     and not any(a.action == 'after_merge' for a in self.state.all_actions()))
        result = self.scheduler.admit(rows, active=self._active_claims(), limits=self._limits(config),
                                      reservations=self._reservations(),
                                      now=now, lane_free=lane_free)
        if result.get('stop_reason'):
            return
        for row in result['admitted']:
            self._drain_commands()
            if self.state.mode != 'running' or self._stop_mode:
                break
            self._begin(row)

    @staticmethod
    def _holds(result, limit_waits):
        """Why each card was held this cycle: {number: {reason, source, until}} from the planner's wait and skip_*
        rows, the scheduler's waits and the loop's own limit waits."""
        holds = {}
        for row in result['ignored']:
            if row.get('action') != 'skip' and row.get('reason'):
                holds[str(row.get('number'))] = {'reason': row['reason'], 'source': 'planner', 'until': None}
        for wait in result['waits'] + limit_waits:
            if wait.get('reason') == ACTIVE_CLAIM_REASON:
                continue  # a running card is busy with its own work, not held back
            holds[str(wait.get('number'))] = {'reason': wait.get('reason'), 'source': wait.get('source', 'scheduler'),
                                              'until': wait.get('until')}
        return holds

    def _refresh_ignored(self):
        """Stuck cards stay out of admission while a fresh startup check still reports them (throttled)."""
        if not self.ignored or (self._ignored_checked is not None and self.mono() - self._ignored_checked < IGNORE_RECHECK):
            return
        self._ignored_checked = self.mono()
        try:
            found = stuck.find(self.root, live_cards=set(self.state.active), run=self.run_script)
            self.ignored = stuck.unresolved(self.ignored, found)
        except Exception as exc:  # noqa: BLE001 - when unreadable they stay ignored
            self._error('stuck_refresh_failed', _clean(exc))

    @staticmethod
    def _retry_after(row):
        """The epoch before which a merge after a merger retry is held (the row's retry_after), else None."""
        value = row.get('retry_after')
        if not isinstance(value, str):
            return None
        try:
            return float(calendar.timegm(time.strptime(value, '%Y-%m-%dT%H:%M:%SZ')))
        except ValueError:
            return None

    def _token_limit_reached(self):
        """Pause admissions once this run's known input + output + cache_write tokens reach limits.max_tokens
        (running sessions finish). Cache reads are shown but not counted. Checked every cycle, so lowering the
        limit, or resuming without raising it, pauses again."""
        cap = self._limit('max_tokens', 0)
        self.state.set_budget_cap(cap)
        total = self.state.run_budget
        if cap <= 0 or total < cap:
            return False
        if self.state.mode == 'running':
            # partial over the counted keys only: an unknown cache read does not make the budget a lower bound
            partial = ' (known tokens only)' if self.state.budget_unknown else ''
            self.state.pause('token limit reached: %d of limits.max_tokens %d (cache reads not counted)%s'
                             % (total, cap, partial))
        return True

    def _capped_cards(self):
        """Cards whose known input + output + cache_write tokens in THIS run (cache reads not counted) have
        reached limits.max_tokens_per_card (in-memory totals;
        the ledger is never read to decide anything, and an earlier run's spend does not count)."""
        cap = self._limit('max_tokens_per_card', 0)
        if cap <= 0:
            return set()
        with self.state._lock:
            return {card for card, total in self.state.card_tokens.items() if total >= cap}

    def _probe_scheduler(self, config):
        """While paused by a scheduler stop_reason: True to skip this cycle, False once the scheduler no
        longer reports one (the pause is lifted). Never flips the mode while the stop_reason persists."""
        if self.state.mode != 'paused' or self.state.pause_reason != self._sched_pause:
            self._sched_pause = None   # an operator or something else took over the pause
            return False
        probe = self.scheduler.admit([], active=[], limits=self._limits(config), reservations=[],
                                     now=self.clock(), lane_free=False)
        if probe.get('stop_reason'):
            return True
        self._sched_pause = None
        self.state.resume()
        return False

    def _rate_limited(self, until, now):
        if self._rate_since is None:
            self._rate_since = now
        if until - self._rate_since > self._limit('rate_limit_max_wait', 3600):
            self._rate_since = None
            self.state.pause('rate limit resets at %s, beyond limits.rate_limit_max_wait' % _iso(until))
            return
        until += self._limit('rate_limit_margin', 0)
        self._hold_until = until
        self.state.event('rate_limited', until=until)

    def _deps_commented(self, number):
        if type(number) is not int or number <= 0:
            return None
        try:
            result = self.run_script(self.root, 'note.sh', 'get', number)
            note = json.loads(result.stdout) if result.rc == 0 else None
        except (ValueError, OSError):
            return None
        value = note.get('deps_commented') if isinstance(note, dict) else None
        return value if isinstance(value, list) else None

    def _active_claims(self):
        """The running actions as the scheduler sees them; `action` lets a read-only one leave scope free."""
        claims = [{'number': a.card, 'provider': a.provider, 'paths': list(a.paths), 'action': a.action,
                   'stage': a.stage, **({'pass': a.review_pass} if a.review_pass is not None else {}),
                   **({'epic': a.epic} if a.epic is not None else {})}
                  for a in self.state.all_actions()]
        for claim in claims:
            self._with_repo(claim, claim['number'])
            if self._claim_ancestors.get(claim['number']):
                claim['ancestors'] = list(self._claim_ancestors[claim['number']])
        return claims

    def _reservations(self):
        """The held scopes as the scheduler sees them, each with the repo of the card holding it."""
        held = [{'card': card, 'paths': list(paths)} for card, paths in list(self.state.reservations.items())]
        for item in held:
            self._with_repo(item, item['card'])
            if self._claim_ancestors.get(item['card']):
                item['ancestors'] = list(self._claim_ancestors[item['card']])
        return held

    def _with_repo(self, claim, card):
        repo = self._claim_repo.get(card)
        if repo:
            claim['repo'] = repo

    def _begin(self, row):
        number, name = row.get('number'), row.get('action')
        if row.get('repo'):
            self._claim_repo[number] = row['repo']
        else:
            self._claim_repo.pop(number, None)
        if name == 'merge':   # the lane keeps no reservation: the scheduler sees its paths among the active
            try:
                self.merge_lane.start(row)
            except Exception as exc:  # noqa: BLE001 - one card's failure must not stop the others
                self._count_exception(number, name, exc)
            return
        if name == 'after_merge':
            self._merger_hold.discard(number)   # its session (an active action) holds the lane from here
        free = row.get('provider') == 'scripts' and name not in ('update_branch', 'land')
        reserved = False
        if not free and name in SCOPE_FREE_ACTIONS:
            # Reads files or writes only its own branch: it holds a slot (state.active) but no scope.
            self.state.event('admitted', card=number, action=name, provider=row.get('provider'))
        elif not free:
            try:
                ignore = ((self.config or {}).get('supervisor') or {}).get('scope_ignore') or []
                raw = list(row.get('declared_paths') or []) + list(row.get('actual_paths') or [])
                kept = scopes.drop_blank(raw)
                if raw and not kept:
                    raise ValueError('invalid scope path')   # never the whole repository by accident
                scope = scopes.normalize(scopes.drop_ignored(kept, ignore), self.root)
            except ValueError as exc:
                self._count_exception(number, name, exc, 'scope: %s' % exc)
                return
            stack = row.get('stack')
            ancestors = stack.get('ancestors') if isinstance(stack, dict) else None
            exempt = tuple(a for a in ancestors if isinstance(a, int)) if isinstance(ancestors, list) else ()
            # only a stacked child passes `exempt`: every other call is the one it always was
            repos = dict(repo=row.get('repo'), home_repo=self._repo())
            held = self.state.reserve(number, scope, ignore=ignore, exempt=exempt, ancestors=exempt, **repos) if exempt \
                else self.state.reserve(number, scope, ignore=ignore, **repos)
            if exempt:
                self._claim_ancestors[number] = list(exempt)
            else:
                self._claim_ancestors.pop(number, None)
            if held is not None:
                return
            reserved = True
            self.state.event('admitted', card=number, action=name, provider=row.get('provider'))
        before = self.state.events[-1]['sequence'] if self.state.events else 0
        try:
            started = self.driver.begin(row)
        except Exception as exc:  # noqa: BLE001 - one card's failure must not stop the others
            self._count_exception(number, name, exc)
            started = None
        if started is None or started.kind != 'session':
            if reserved and number not in self.state.active:
                self.state.release(number)
            # Re-plan at once only when the action changed something; a failure waits for the timer.
            if not any(e['sequence'] > before and e['type'] == 'action_failed' for e in list(self.state.events)):
                self._want_cycle = True
