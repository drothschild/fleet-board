"""Deterministic, bounded admission policy for persistent supervisor jobs.

The scheduler owns policy only. Callers provide an immutable planner snapshot,
current claims, validated limits, and an atomic attempt-preparation callback.
Clock and planning are injectable so tests never wait on wall time.
"""
from concurrent.futures import ThreadPoolExecutor
import copy
import math
import re
import threading

from . import scopes

_ACTION_CLASS = {
    'continue_implementor': 0, 'fix': 0, 'review': 0, 'review_stage': 0,
    'start_review': 1, 'unblock': 1, 'update_branch': 1, 'land': 1, 'advance_stage': 1, 'move_to_review': 1, 'to_human_qa': 1,
    'mark_ready': 1, 'verify_main': 1, 'finish': 1, 'block': 1, 'file_pending': 1, 'merge': 1,
    'after_merge': 1, 'merge_refusal': 1, 'check_premise': 1, 'draft_followup': 1, 'rerun_checks': 1, 'checks_failed': 1,
    'record_epic': 1,
    'start': 2,
}
# Planned actions that are never admitted and never attention. skip_* and wait become
# class 1 only when they carry work (see _has_work).
_IGNORED = ('skip', 'skip_no_acceptance', 'skip_card_lint', 'wait')
_WORK_CLASS = 1
# Actions that change no file another card works on: a review (start_review is its first round) or a
# stage review reads the PR, a branch update merges the base into the card's own branch, and a merge
# changes only main and the merging card's own branch and worktree. A red-checks re-run or a
# checks_failed record touches only the card's own PR and note. They take a slot and wait for their
# own card, but neither wait on another card's scope nor block one, so a writer never holds them up.
SCOPE_FREE_ACTIONS = frozenset({'start_review', 'review', 'review_stage', 'update_branch', 'land', 'after_merge', 'merge_refusal', 'merge',
                               'rerun_checks', 'checks_failed', 'check_premise', 'draft_followup', 'record_epic'})
# record_epic: one per epic at a time (each session revises the design the next one reads)
RECORD_EPIC = 'record_epic'
# The review actions a card may run together: they read the PR and write nothing a sibling reads, so one card's
# `review`, `review_stage` and `start_review` rows share its slot rules. Every other action of a card runs alone.
REVIEWER_ACTIONS = frozenset({'start_review', 'review', 'review_stage'})
# Provider label of script-only actions: never capped by provider_concurrency.
_SCRIPTS = 'scripts'
_PRIORITY = {'high': 0, 'normal': 1, 'low': 2}


class _BoundedExecutor:
    """Thread pool with a hard bound on running plus queued submissions."""
    def __init__(self, workers, queue_limit, name):
        if type(workers) is not int or workers < 1 or type(queue_limit) is not int or queue_limit < 0:
            raise ValueError('invalid ' + name + ' capacity')
        self._pool = ThreadPoolExecutor(max_workers=workers)
        self._slots = threading.BoundedSemaphore(workers + queue_limit)
        self.name = name

    def submit(self, operation, *args, **kwargs):
        if not self._slots.acquire(blocking=False):
            raise RuntimeError(self.name + ' queue is full')
        try:
            future = self._pool.submit(operation, *args, **kwargs)
        except Exception:
            self._slots.release()
            raise
        future.add_done_callback(lambda _future: self._slots.release())
        return future

    def shutdown(self, wait=False, cancel_futures=True):
        self._pool.shutdown(wait=wait, cancel_futures=cancel_futures)


class _SystemTimerDriver:
    def __init__(self, clock):
        self.clock = clock

    def call_at(self, when, callback):
        timer = threading.Timer(max(0, when - self.clock()), callback)
        timer.daemon = True
        timer.start()
        return timer


def _stage_of(item):
    stage = item.get('stage')
    return stage.get('name') if isinstance(stage, dict) else stage


def _reviewer_of(item):
    """The reviewer an action stands for: its action, its stage and, for a stage run in several passes, the pass."""
    return (item.get('action'), _stage_of(item), item.get('pass'))


def _share_card(row, other):
    """True when two actions of one card may run together: both are reviewer actions and they are not the same
    reviewer (the planner keeps planning a reviewer that has not reported yet, so a running one is not run twice).
    Two passes of one stage are two reviewers."""
    return (row.get('action') in REVIEWER_ACTIONS and other.get('action') in REVIEWER_ACTIONS
            and _reviewer_of(row) != _reviewer_of(other))


def _ancestors(row):
    """The card numbers (as strings) of a stacked candidate's `stack.ancestors`; none for any other row."""
    stack = row.get('stack')
    found = stack.get('ancestors') if isinstance(stack, dict) else None
    if found is None:   # a reservation or running claim carries its card's ancestors directly
        found = row.get('ancestors')
    return {str(x) for x in found} if isinstance(found, list) else set()


def _has_work(row):
    """True for a skip_no_acceptance / skip_card_lint / wait row that needs an action.

    comment_needed means a card comment is owed. A `wait` also has work when its
    `waiting_on` list is non-empty and differs from `deps_commented`, the list the
    manager note last commented (set by the loop/driver; the scheduler has no note,
    so a missing field counts as "differs").
    """
    if row.get('comment_needed'):
        return True
    if row.get('action') == 'wait':
        waiting = row.get('waiting_on') or []
        return bool(waiting) and {str(x) for x in waiting} != {str(x) for x in row.get('deps_commented') or []}
    return False


class Scheduler:
    """Bounded, thread-safe admissions with fake-clock friendly timing."""
    def __init__(self, clock=None, state=None, max_workers=4, max_control_workers=2,
                 plan_queue_limit=16, control_queue_limit=16, priority_workers=2,
                 priority_queue_limit=32, timer_scheduler=None):
        self.clock = clock or __import__('time').time
        self.state = copy.deepcopy(state or {})
        self.state.setdefault('eligible_since', {})
        self.state.setdefault('rate_limit_since', {})
        self._lock = threading.RLock()
        self._cycles = threading.Semaphore(1)
        self._planning = _BoundedExecutor(max(1, int(max_workers)), plan_queue_limit, 'planning')
        self._control = _BoundedExecutor(max(1, int(max_control_workers)), control_queue_limit, 'control')
        self._priority_control = _BoundedExecutor(max(1, int(priority_workers)), priority_queue_limit, 'priority control')
        self._snapshot_control = _BoundedExecutor(1, 1, 'snapshot delivery')
        self._cycle_future = None
        self._cycle_pending = False
        self._cycle_request = None
        self._limits = None
        self._last_launch = self.state.get('last_launch_at')
        self._timer_scheduler = timer_scheduler or _SystemTimerDriver(self.clock)
        self._attempt_timers = {}

    def close(self):
        with self._lock:
            for handles in self._attempt_timers.values():
                for handle in handles:
                    _cancel_timer(handle)
            self._attempt_timers.clear()
        self._planning.shutdown(wait=False, cancel_futures=True)
        self._control.shutdown(wait=False, cancel_futures=True)
        self._priority_control.shutdown(wait=False, cancel_futures=True)
        self._snapshot_control.shutdown(wait=False, cancel_futures=True)

    def reload(self, limits):
        """Atomically install valid limits; invalid reload closes admissions."""
        try:
            _validate_limits(limits)
        except (TypeError, ValueError):
            with self._lock:
                self._limits = None
            return False
        with self._lock:
            self._limits = dict(limits)
        return True

    def plan_async(self, planner, *args, **kwargs):
        """Run a slow planner away from control operations and timers."""
        return self._planning.submit(planner, *args, **kwargs)

    def request_cycle(self, planner, on_snapshot=None, *args, **kwargs):
        """Queue one bounded planning snapshot and coalesce overlapping triggers.

        The returned Future represents the current snapshot. Extra triggers
        while it runs set one pending rerun, never a queue of stale plans.
        Snapshot delivery is dispatched on the control pool so slow planning
        cannot consume control capacity.
        """
        with self._lock:
            if self._cycle_future is not None and not self._cycle_future.done():
                self._cycle_pending = True
                return self._cycle_future
            self._cycle_request = (planner, on_snapshot, args, kwargs)
            return self._start_cycle_locked()

    def _start_cycle_locked(self):
        planner, callback, args, kwargs = self._cycle_request
        future = self._planning.submit(planner, *args, **kwargs)
        self._cycle_future = future

        def finished(done):
            try:
                snapshot = done.result()
            except Exception:
                snapshot = None
            with self._lock:
                if self._cycle_pending:
                    self._cycle_pending = False
                    self._start_cycle_locked()
            if callback is not None:
                self._deliver_snapshot(callback, snapshot)
        future.add_done_callback(finished)
        return future

    def _deliver_snapshot(self, callback, snapshot):
        """Keep cycle progress independent from saturated normal controls."""
        try:
            self._control.submit(callback, snapshot)
            return
        except RuntimeError:
            pass
        try:
            self._snapshot_control.submit(callback, snapshot)
        except RuntimeError:
            # Both bounded queues are full: deliver synchronously only as the
            # final fallback, after the coalesced-cycle state was advanced.
            callback(snapshot)

    def control_async(self, operation, *args, **kwargs):
        """Submit control work; status/cancel use reserved responsive capacity."""
        kind = kwargs.pop('kind', 'normal')
        if kind in ('status', 'cancel'):
            return self._priority_control.submit(operation, *args, **kwargs)
        if kind != 'normal':
            raise ValueError('unknown control operation kind')
        return self._control.submit(operation, *args, **kwargs)

    def watch_attempt(self, attempt, on_deadline=None, on_cancel_grace=None):
        """Independently schedule deadline and cancel-grace notifications.

        Timer callbacks run even while planning is blocked. They use a reserved
        control pool; if that bounded pool is saturated, delivery runs directly
        on the timer thread rather than dropping a cancellation signal.
        """
        if not isinstance(attempt, dict) or not isinstance(attempt.get('attempt_id'), str) or not attempt['attempt_id']:
            raise ValueError('invalid timed attempt')
        attempt_id = attempt['attempt_id']
        registrations = []
        for field, callback in (('deadline', on_deadline), ('cancel_grace_deadline', on_cancel_grace)):
            when = attempt.get(field)
            if callback is None or when is None:
                continue
            if type(when) not in (int, float) or not math.isfinite(when):
                raise ValueError('invalid attempt timer')
            snapshot = copy.deepcopy(attempt)

            def fire(callback=callback, snapshot=snapshot):
                try:
                    self._priority_control.submit(callback, copy.deepcopy(snapshot))
                except RuntimeError:
                    callback(copy.deepcopy(snapshot))

            registrations.append(self._timer_scheduler.call_at(when, fire))
        with self._lock:
            old = self._attempt_timers.pop(attempt_id, [])
            for handle in old:
                _cancel_timer(handle)
            self._attempt_timers[attempt_id] = registrations
        return len(registrations)

    def cancel_attempt_timers(self, attempt_id):
        with self._lock:
            handles = self._attempt_timers.pop(attempt_id, [])
        for handle in handles:
            _cancel_timer(handle)
        return len(handles)

    def export_state(self):
        return copy.deepcopy(self.state)

    def due_timers(self, attempts, now=None):
        """Return expired attempt deadlines and cancellation grace timers."""
        now = self.clock() if now is None else now
        due = []
        for attempt in attempts:
            deadline = attempt.get('deadline')
            grace = attempt.get('cancel_grace_deadline')
            if isinstance(deadline, (int, float)) and now >= deadline and not attempt.get('cancel_requested_at'):
                due.append({'attempt_id': attempt.get('attempt_id'), 'kind': 'deadline'})
            if isinstance(grace, (int, float)) and now >= grace:
                due.append({'attempt_id': attempt.get('attempt_id'), 'kind': 'cancel_grace'})
        return due

    def admit(self, candidates, active=None, limits=None, validate=None, prepare=None, now=None, reservations=None,
              lane_free=False):
        """Select fitting candidates and optionally prepare each atomically.

        `validate(candidate)` rechecks board/head/revision immediately before
        `prepare(candidate)` claims resources and creates its durable attempt.
        A rejected candidate consumes no capacity or scope.

        The provider of a candidate is its `provider` key (annotated by the loop);
        none means "default". A `merge` is admitted only when `lane_free` is True,
        and at most one per call. Returns admitted, active, attention, waits,
        ignored, stop_reason and state.
        """
        now = self.clock() if now is None else now
        active = [dict(item) for item in (active or [])]
        reservations = [dict(item) for item in (reservations or [])]
        limits = limits if limits is not None else self._limits
        try:
            _validate_limits(limits)
        except (TypeError, ValueError):
            return {'admitted': [], 'active': active, 'attention': [], 'waits': [], 'ignored': [], 'stop_reason': 'invalid limits', 'state': self.export_state()}
        with self._cycles, self._lock:
            return self._admit_locked(candidates, active, limits, validate, prepare, now, reservations, lane_free)

    def _admit_locked(self, candidates, active, limits, validate, prepare, now, reservations=None, lane_free=False):
        reservations = reservations or []
        eligible, attention, waits, ignored = [], [], [], []
        seen = set(self.state['eligible_since'])
        for original in candidates:
            c = dict(original)
            number = c.get('number')
            action = c.get('action')
            if action in _IGNORED:
                if action == 'skip' or not _has_work(c):
                    ignored.append({'number': number, 'action': action, 'reason': c.get('reason')})
                    continue
            elif action not in _ACTION_CLASS:
                attention.append({'number': number, 'reason': c.get('reason') or 'unknown workflow state; reconciliation required'})
                continue
            if c.get('priority_conflict') or c.get('priority') == 'conflict':
                attention.append({'number': number, 'reason': 'conflicting priority labels'})
                continue
            if c.get('scope_complete') is False:
                waits.append({'number': number, 'reason': 'actual scope is incomplete'})
                continue
            key = str(number)
            if key not in seen:
                self.state['eligible_since'][key] = c.get('eligible_since', now)
            # Preserve age while workflow eligibility remains continuous.
            since = self.state['eligible_since'][key]
            c['eligible_since'] = since
            priority = c.get('priority', 'normal')
            if priority not in _PRIORITY:
                attention.append({'number': number, 'reason': 'invalid priority'})
                continue
            base = _ACTION_CLASS.get(action, _WORK_CLASS) * 3 + _PRIORITY[priority]
            age = max(0, int((now - since) // max(1, limits.get('aging_seconds', 900))))
            c['_rank'] = max(0, base - age)
            eligible.append(c)
        def same_card(item, number):
            return str(item.get('number', item.get('card'))) == str(number)

        # Keep unknown workflow candidates out of scheduling without disturbing claims.
        ordered = sorted(eligible, key=lambda c: (c['_rank'], c['eligible_since'], c.get('number', 0)))
        admitted = []
        occupied = list(active)
        provider_counts = {}
        for item in occupied:
            provider_counts[item.get('provider')] = provider_counts.get(item.get('provider'), 0) + 1
        last_launch = limits.get('last_launch_at', self._last_launch)
        # supervisor.scope_ignore: paths every PR touches (version manifests) never overlap
        ignore = limits.get('scope_ignore') or []
        home_repo = limits.get('home_repo') or None   # a missing repo on a claim is this repo
        for c in ordered:
            number = c.get('number')
            provider = c.get('provider') or 'default'
            if any(same_card(x, number) and not _share_card(c, x) for x in active):
                waits.append({'number': number, 'reason': 'card already has an active claim'}); continue
            if c.get('action') == RECORD_EPIC:
                # one record_epic per epic: none beside a running one or one admitted earlier this cycle
                busy = next((x for x in occupied + admitted if x.get('action') == RECORD_EPIC
                             and x.get('epic') is not None and x.get('epic') == c.get('epic')), None)
                if busy is not None:
                    waits.append({'number': number, 'reason': 'E%s is recording C%s' % (c.get('epic'), busy.get('number'))})
                    continue
            retry_at = limits.get('retry_at', {}).get(str(number))
            if retry_at is not None and now < retry_at:
                waits.append({'number': number, 'reason': 'retry backoff', 'until': retry_at}); continue
            # Script actions (except update_branch/land/merge) run synchronously in the driver and
            # hold no claim: no rate wait, caps or scope checks, and they occupy nothing.
            free = provider == _SCRIPTS and c.get('action') not in ('update_branch', 'land', 'merge')
            read_only = c.get('action') in SCOPE_FREE_ACTIONS
            rate_wait = limits.get('rate_limit_wait', {})
            rate_until = rate_wait.get(provider) if isinstance(rate_wait, dict) else rate_wait
            if free:
                pass
            elif rate_until is not None and now < rate_until:
                key = str(provider)
                since = self.state['rate_limit_since'].setdefault(key, now)
                cap_deadline = since + limits.get('max_rate_wait', float('inf'))
                if now >= cap_deadline:
                    attention.append({'number': number, 'reason': 'provider rate-limit wait cap reached'})
                    continue
                waits.append({'number': number, 'reason': 'provider rate limit', 'until': min(rate_until, cap_deadline)}); continue
            elif rate_until is None or now >= rate_until:
                self.state['rate_limit_since'].pop(str(provider), None)
            spacing = limits.get('min_launch_gap', 0)
            if last_launch is not None and now - last_launch < spacing:
                waits.append({'number': number, 'reason': 'launch spacing', 'until': last_launch + spacing}); continue
            if c.get('action') == 'merge' and not lane_free:
                waits.append({'number': number, 'reason': 'merge lane busy'}); continue
            if not free and len(occupied) >= limits['global']:
                waits.append({'number': number, 'reason': 'global capacity'}); continue
            provider_cap = limits['providers'].get(provider, limits['providers'].get('*', limits['global']))
            if not free and provider_counts.get(provider, 0) >= provider_cap:
                waits.append({'number': number, 'reason': 'provider capacity'}); continue
            mine = [x for x in occupied if same_card(x, number)]
            if mine and not all(_share_card(c, x) for x in mine) \
                    and len(mine) >= limits.get('per_card', 1):
                waits.append({'number': number, 'reason': 'card capacity'}); continue
            paths = scopes.drop_ignored((c.get('declared_paths') or []) + (c.get('actual_paths') or []), ignore)
            exempt = _ancestors(c)   # a stacked child's start is not held by its ancestors' scope
            reserved = None if free or read_only else next((x for x in reservations if str(x.get('card', x.get('number'))) != str(number)
                             and str(x.get('card', x.get('number'))) not in exempt
                             and str(number) not in _ancestors(x)   # a card stacked on this one never holds it
                             and scopes.same_repo(c.get('repo'), x.get('repo'), home_repo)
                             and scopes.overlap(paths, scopes.drop_ignored(x.get('paths'), ignore))), None)
            if reserved:
                waits.append({'number': number, 'reason': 'scope reserved by #' + str(reserved.get('card', reserved.get('number')))})
                continue
            conflict = next((x for x in occupied if (same_card(x, number) and not _share_card(c, x))
                             or (not free and not read_only and x.get('action') not in SCOPE_FREE_ACTIONS
                                 and str(x.get('number')) not in exempt
                                 and str(number) not in _ancestors(x)
                                 and scopes.same_repo(c.get('repo'), x.get('repo'), home_repo)
                                 and scopes.overlap(paths, scopes.drop_ignored(x.get('paths'), ignore)))), None)
            if conflict:
                waits.append({'number': number, 'reason': 'scope or card conflict'}); continue
            if validate is not None and not validate(dict(c)):
                waits.append({'number': number, 'reason': 'candidate preconditions changed'}); continue
            if prepare is not None:
                try:
                    claim = prepare(dict(c))
                except (ValueError, RuntimeError) as exc:
                    waits.append({'number': number, 'reason': str(exc)}); continue
                if claim is False or claim is None:
                    waits.append({'number': number, 'reason': 'atomic preparation rejected'}); continue
                if isinstance(claim, dict):
                    item = dict(claim)
                else:
                    item = {'number': number, 'provider': provider, 'paths': paths}
            else:
                item = {'number': number, 'provider': provider, 'paths': paths}
            if c.get('repo'):
                item.setdefault('repo', c['repo'])
            item.setdefault('number', number); item.setdefault('provider', provider); item.setdefault('paths', paths)
            item.setdefault('action', c.get('action'))
            for key in ('stage', 'pass', 'epic'):   # which reviewer, or which epic a record_epic writes
                if c.get(key) is not None:
                    item.setdefault(key, c[key])
            admitted.append(c)
            if free:
                continue
            occupied.append(item)
            provider_counts[provider] = provider_counts.get(provider, 0) + 1
            last_launch = now
            if c.get('action') == 'merge':
                lane_free = False
        admitted_numbers = {str(c.get('number')) for c in admitted}
        self.state['eligible_since'] = {k: v for k, v in self.state['eligible_since'].items()
                                        if k in admitted_numbers or any(str(c.get('number')) == k for c in eligible)}
        self._last_launch = last_launch
        self.state['last_launch_at'] = self._last_launch
        return {'admitted': [{k:v for k,v in c.items() if not k.startswith('_')} for c in admitted],
                'active': occupied, 'attention': attention, 'waits': waits, 'ignored': ignored, 'stop_reason': None,
                'state': self.export_state()}


def _cancel_timer(handle):
    cancel = getattr(handle, 'cancel', None)
    if callable(cancel):
        cancel()
    elif isinstance(handle, dict):
        handle['cancelled'] = True


def _validate_limits(limits):
    if not isinstance(limits, dict):
        raise ValueError('limits must be an object')
    for key in ('global',):
        if type(limits.get(key)) is not int or limits[key] < 1:
            raise ValueError('invalid global cap')
    if not isinstance(limits.get('providers'), dict) or any(type(v) is not int or v < 1 for v in limits['providers'].values()):
        raise ValueError('invalid provider caps')
    if type(limits.get('per_card', 1)) is not int or limits.get('per_card', 1) < 1:
        raise ValueError('invalid card cap')
    for key in ('aging_seconds', 'min_launch_gap', 'max_rate_wait'):
        if key in limits and (type(limits[key]) not in (int, float) or limits[key] < 0):
            raise ValueError('invalid ' + key)
    if 'scope_ignore' in limits and (not isinstance(limits['scope_ignore'], list)
                                     or any(not isinstance(g, str) or not g for g in limits['scope_ignore'])):
        raise ValueError('invalid scope_ignore')
    for glob in limits.get('scope_ignore') or []:
        try:
            re.compile(scopes.glob_regex(glob))
        except re.error as exc:
            raise ValueError('invalid scope_ignore glob %r: %s' % (glob, exc))
    if 'retry_at' in limits and not isinstance(limits['retry_at'], dict):
        raise ValueError('invalid retry schedule')
    rate_wait = limits.get('rate_limit_wait', {})
    if isinstance(rate_wait, dict):
        values = rate_wait.values()
    else:
        values = (rate_wait,)
    if any(type(value) not in (int, float) or value < 0 for value in values):
        raise ValueError('invalid rate-limit wait')
