"""The card driver: a deterministic port of the manager agent's per-card job.

`CardDriver.begin(candidate)` runs one planned action for one card. Script-only actions run to the end and
return Started("done"). A role action (`start`, `continue_implementor`, `start_review`, `review`,
`review_stage`, `fix`, and the merger's `after_merge` and `merge_refusal`) runs its setup steps, launches the
role and returns Started("session") with `action.session` set; when that session ends the caller passes its
RoleResult to `finish`, which checks the report, applies it to the card's note and board state and returns an
Outcome. A rejected report is re-dispatched once (Outcome.redispatch, `action.session` is the new session).
`merge` belongs to the merge lane and is refused here; `begin_merger` starts the merger after the lane merged
(`merged`, report mode after_merge) or was refused (`refused`, report mode refusal).

Every value handed to a script is validated first (numbers are positive ints, a branch is
`fleet/<n>-<slug>`, a worktree is an absolute path, a state is one of the board's states, and nothing
starts with "-"). A failed step ends the action; earlier steps stand. A failure that is not an
uncounted action merges `action_failures + 1` and the first stderr line into the card's manager note.
"""
import calendar
import datetime
import hashlib
import json
import os
import posixpath
import pwd
import re
import shutil
import tempfile
import time
from collections import namedtuple
from pathlib import Path

from . import markers as _markers, paths, repos as _repos, resolver, roles as _roles, scopes, scripts, usage as _usage
from .state import Action, ledger_column


def local_login():
    """The login accept.sh records (board-lib.sh fb_login): FLEET_BOARD_USER, else USER, else `id -un`."""
    found = os.environ.get('FLEET_BOARD_USER') or os.environ.get('USER')
    if found:
        return found
    try:
        return pwd.getpwuid(os.geteuid()).pw_name
    except (KeyError, OSError):
        return None


def accepted_sha(note):
    """The PR head a person accepted with accept.sh, when the entry is this login's; else None.

    In round 1 the reviewer compares against it instead of the merge-base, so the commits and test
    edits up to it are not raised again."""
    entry = note.get('accepted') if isinstance(note, dict) else None
    if not isinstance(entry, dict) or not entry.get('login') or entry.get('login') != local_login():
        return None
    sha = entry.get('sha')
    return sha if isinstance(sha, str) and _SHA.fullmatch(sha) else None


def review_for(note, stage, column):
    """The review record a reviewer is judged on, by the planner's rule (tick-plan.sh card_input).

    In in_review the evidence reviewer and the routed stages report in parallel, so last_review may hold
    another reviewer's report: the evidence reviewer (stage None) is judged on last_review unless that is a
    stage's record, then on note.reviews.evidence; a stage on its own note.reviews entry. Elsewhere it is
    last_review. Always a dict ({} when there is none)."""
    note = note if isinstance(note, dict) else {}
    last = note.get('last_review') if isinstance(note.get('last_review'), dict) else {}
    if column != 'in_review':
        return last
    reviews = note.get('reviews') if isinstance(note.get('reviews'), dict) else {}
    if stage:
        own = reviews.get(stage)
        return own if isinstance(own, dict) else (last if last.get('stage') == stage else {})
    if last.get('stage'):
        own = reviews.get('evidence')
        return own if isinstance(own, dict) else {}
    return last

Started = namedtuple('Started', 'kind action')
Outcome = namedtuple('Outcome', 'card progressed redispatch provider_failure')

SCRIPT_ACTIONS = frozenset((
    'advance_stage', 'move_to_review', 'update_branch', 'land', 'block', 'to_human_qa', 'mark_ready', 'verify_main', 'finish', 'unblock',
    'file_pending', 'rerun_checks', 'checks_failed', 'skip_no_acceptance', 'skip_card_lint', 'wait', 'skip',
))
ROLE_ACTIONS = frozenset(('start', 'continue_implementor', 'start_review', 'review', 'review_stage', 'fix',
                          'after_merge', 'merge_refusal', 'check_premise', 'draft_followup', 'record_epic'))
_ROLE_OF = {'start': 'implementor', 'continue_implementor': 'implementor', 'start_review': 'reviewer',
            'review': 'reviewer', 'review_stage': 'stage-reviewer', 'fix': 'fixer',
            'after_merge': 'merger', 'merge_refusal': 'merger', 'check_premise': 'checker',
            'draft_followup': 'checker', 'record_epic': 'architect'}
# begin_merger's mode (the lane's outcome kind, or the report mode itself) -> the card action
_MERGER_ACTION = {'merged': 'after_merge', 'after_merge': 'after_merge', 'refused': 'merge_refusal',
                  'refusal': 'merge_refusal'}
DEFAULT_PERSONA = Path(__file__).resolve().parent / 'defaults' / 'merger-persona.md'
PR_FILES_LIMIT = 100   # gh pr view --json files lists at most this many: a full list cannot prove the persona untouched
_CONFLICT = re.compile(r'conflict', re.I)
_SCRIPT_RUNNERS = ('stage-review', 'evidence-review')
_RUNNER_MARGIN = 300   # seconds past implementor-run.sh's own timeout, for its post-run check, before it is killed
_STOP_CHECK_GRACE = 120   # at least this long from the TERM of a provider implementor to its KILL, for the same check
_UNCOUNTED = frozenset(('wait', 'skip'))
_FLAGS = frozenset(('--all', '--qa-summary', '--role', '--commits-since-review', '--mode', '--by', '--sha', '--pass',
                    '--design-file', '--expect-rev', '-'))
_FIXED_BEFORE = ('backlog', 'ready', 'in_progress', 'in_review')
_MERGING = ('merging',)
_FIXED_AFTER = ('human_qa', 'blocked', 'done', 'wont_do')
# a card that leaves merging drops its merge records
_LEFT_MERGING = {'pending_merge': None, 'merge_refusal': None, 'merge_retry': None}
_BRANCH = re.compile(r'fleet/[0-9]+-[a-z0-9-]{1,40}')
_REPO = re.compile(r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$')
_SHA = re.compile(r'[0-9a-f]{4,64}')
_HEAD = re.compile(r'[0-9a-fA-F]{4,64}')
_NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9._:/\[\]-]*')
_REF = re.compile(r'[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#[0-9]+')
_STAGE = re.compile(r'[a-z][a-z0-9_]*')
_AFTER_MERGE = re.compile(r'(?m)^##[ \t]+After merge[ \t]*$')
_NO_PROGRESS = re.compile(r'no progress after (\d+) attempts?: (.*)', re.S)
_RESET = {'action_failures': 0, 'last_action_error': None}
_REVIEW_LOOP = 'review loop:'   # the planner's reason prefix for a block at an unchanged head (tick-plan.sh)
CHECK_INSTRUCTIONS = Path(__file__).resolve().parent / 'defaults' / 'premise-check-prompt.md'
RECORD_INSTRUCTIONS = Path(__file__).resolve().parent / 'defaults' / 'epic-record-prompt.md'
_PR_URL = re.compile(r'^https?://([A-Za-z0-9.-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/pull/([1-9][0-9]{0,9})/?$')
_RECORD_STATES = ('backlog', 'ready')   # the siblings a record may mark for a recheck: not started, no pull request
_UNRECORDED_AFTER = 3   # record failures of one card before the epic logs it as unrecorded
_CHECK_FAILED = 'premise check failed: %s; move the card to Ready to start it without a check'
_CHECK_FAILED_PREFIX = 'premise check failed: '
_PREMISE_UNSETTLED = 'Waiting for a person: the premise check could not settle this card.'
_PREMISE_CLOSE = 'Waiting for a person: close as already built?'
_PREMISE_REWRITE = 'Waiting for a person: approve this rewrite?'
_SEVERE = ('Critical', 'Important')
_SKIP_MARKER = '<!-- fleet-board:skip-no-acceptance -->'
_CLEAN = re.compile(r'[^\x00-\x1f\x7f]+')


def _iso(seconds):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(seconds))


def format_duration(seconds):
    """`45s`, `4m 12s` or `1h 03m`: seconds under a minute, minutes under an hour, otherwise hours."""
    seconds = max(0, int(seconds))
    if seconds < 60:
        return '%ds' % seconds
    if seconds < 3600:
        return '%dm %02ds' % (seconds // 60, seconds % 60)
    return '%dh %02dm' % (seconds // 3600, seconds % 3600 // 60)


def _epoch(text):
    return calendar.timegm(time.strptime(text, '%Y-%m-%dT%H:%M:%SZ'))


def duration_comment(line):
    """The card comment for one ledger line: `<column> · <action> · <duration> (<model>)`; no suffix when the
    model is unknown."""
    column = ' '.join(word.capitalize() for word in str(line['column']).split('_'))
    text = '%s \u00b7 %s \u00b7 %s' % (column, line['action'],
                                       format_duration(_epoch(line['ended_at']) - _epoch(line['started_at'])))
    return text + (' (%s)' % line['model'] if line.get('model') else '')


QA_BUILD_TIMEOUT = 1800
VERIFY_TIMEOUT = 1800


def commits_since_review_args(sha):
    """The git arguments that count the PR's own commits after the reviewed `sha`: first-parent and non-merge,
    so a merge of main (update-branch.sh) and main's commits behind it are not counted as the fixer's."""
    return ('rev-list', '--count', '--first-parent', '--no-merges', sha + '..HEAD')


_VERSION_LINE = re.compile(r'^([ \t]*"version"[ \t]*:[ \t]*)"[^"]*"([ \t]*,?[ \t]*\r?)$')


def _mask_versions(text):
    """The text with every whole-line "version" string value replaced by "@"."""
    return [_VERSION_LINE.sub(r'\1"@"\2', line) for line in text.split('\n')]


_SEMVER = re.compile(r'^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$')


def _semver_key(value):
    """A sort key for a semver string (None when it is not one): the core, then a release above its prereleases,
    then prerelease identifiers (digits below letters, a longer list above its prefix)."""
    m = _SEMVER.match(value) if isinstance(value, str) else None
    if not m:
        return None
    pre = m.group(4)
    ids = [(0, int(i), '') if i.isdigit() else (1, 0, i) for i in pre.split('.')] if pre else None
    return (tuple(int(m.group(n)) for n in (1, 2, 3)), ids is None, ids or [])


def _version_paths(doc, path=()):
    """Every path to a string "version" value in the JSON document."""
    if isinstance(doc, dict):
        for k, v in doc.items():
            if k == 'version' and isinstance(v, str):
                yield path + (k,)
            else:
                yield from _version_paths(v, path + (k,))
    elif isinstance(doc, list):
        for i, v in enumerate(doc):
            yield from _version_paths(v, path + (i,))


def _get_path(doc, path):
    for k in path:
        try:
            doc = doc[k]
        except (KeyError, IndexError, TypeError):
            return None
    return doc


def _raise_ok(old_text, new_text):
    """True when both texts parse and every string "version" value that differs sits at the top level or under
    plugins[], and is semver strictly above the old value (the keys review-drift.sh allows)."""
    try:
        old, new = json.loads(old_text), json.loads(new_text)
    except ValueError:
        return False
    for path in set(_version_paths(old)) | set(_version_paths(new)):
        before, after = _get_path(old, path), _get_path(new, path)
        if before == after:
            continue
        allowed = path == ('version',) or (len(path) == 3 and path[0] == 'plugins' and isinstance(path[1], int))
        lo, hi = _semver_key(before), _semver_key(after)
        if not allowed or lo is None or hi is None or hi <= lo:
            return False
    return True


def _version_only(git, cwd, sha, version_files):
    """True when the one-parent commit `sha` modifies only files `version_files` matches, and only in whole-line
    "version" values (what update-branch.sh's "Raise versions above origin/<base>" commit does)."""
    if not version_files:
        return False
    listing = git(cwd, 'diff-tree', '--no-commit-id', '--no-renames', '-r', '--name-status', sha + '^', sha)
    if listing.rc != 0 or not listing.stdout.strip():
        return False
    for line in listing.stdout.splitlines():
        status, _, path = line.partition('\t')
        if status != 'M' or not any(scopes.glob_match(g, path) for g in version_files):
            return False
        old = git(cwd, 'show', sha + '^:' + path)
        new = git(cwd, 'show', sha + ':' + path)
        if old.rc != 0 or new.rc != 0 or _mask_versions(old.stdout) != _mask_versions(new.stdout):
            return False
        if not _raise_ok(old.stdout, new.stdout):
            return False
    return True


def commits_since_review(git, cwd, sha, version_files=()):
    """The PR's own commits after the reviewed `sha`, as a digit string (or None when git fails): first-parent
    and non-merge (a merge of the base is not the fixer's), and not a version-only commit."""
    counted = git(cwd, *commits_since_review_args(sha))
    if counted.rc != 0 or not counted.stdout.strip().isdigit():
        return None
    if counted.stdout.strip() == '0':
        return '0'
    listing = git(cwd, 'rev-list', '--first-parent', '--no-merges', sha + '..HEAD')
    if listing.rc != 0:
        return None
    return str(sum(1 for c in listing.stdout.split() if not _version_only(git, cwd, c, version_files)))


class _Fail(Exception):
    """A step failed; the message is the one line recorded as last_action_error."""


class _Attention(Exception):
    """The merger cannot run or decide safely: the card stays in merging, flagged for a person."""


class _Invalid(_Fail):
    def __init__(self, field, value):
        super().__init__('invalid %s: %s' % (field, _first_line(str(value))))


def _posint(value):
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def _first_line(text):
    for line in (text or '').splitlines():
        line = ''.join(ch if ch >= ' ' else ' ' for ch in line).strip()
        if line:
            return line[:300]
    return ''


def _json(text):
    try:
        return json.loads(text)
    except ValueError:
        return None


def _gh(root, *args):
    return scripts.run_argv(root, ['gh'] + [str(a) for a in args], timeout=120)


def _git(cwd, *args):
    try:
        return scripts.run_argv(cwd, ['git'] + [str(a) for a in args], timeout=60)
    except OSError as exc:
        return scripts.ScriptResult(127, '', str(exc), False)


def _left(items, filed):
    titles = {str(f.get('title', '')).lower() for f in filed if isinstance(f, dict)}
    return [i for i in items if str(i.get('title', '')).lower() not in titles]


def _union(first, second):
    seen, out = set(), []
    for item in list(first) + list(second):
        key = str(item.get('title', '')).lower() if isinstance(item, dict) else None
        if key is not None and key not in seen:
            seen.add(key)
            out.append(item)
    return out


class _Ctx:
    """One action on one card: validated values, script steps, note reads and merges, comments."""

    def __init__(self, driver, row, config, tmp):
        self.d, self.row, self.config, self.tmp = driver, row, config, tmp
        self.n = row['number']
        self.action = None
        self.attempts_before = None   # implementor_attempts before this dispatch charged one
        self._files = 0
        self._released = False
        self._checkout = None
        self.reached_done = False

    # values -------------------------------------------------------------------------------------------
    def states(self):
        stages = [s['name'] for s in ((self.config.get('review') or {}).get('stages') or [])
                  if isinstance(s, dict) and isinstance(s.get('name'), str) and _STAGE.fullmatch(s['name'])]
        return _FIXED_BEFORE + tuple('review_' + s for s in stages) + _MERGING + _FIXED_AFTER

    def state_name(self, value):
        if not isinstance(value, str) or value not in self.states():
            raise _Invalid('state', value)
        return value

    def branch(self):
        value = self.row.get('branch')
        if not isinstance(value, str) or not _BRANCH.fullmatch(value):
            raise _Invalid('branch', value)
        return value

    def worktree(self):
        value = self.row.get('worktree')
        if not isinstance(value, str) or not os.path.isabs(value) or any(ch < ' ' for ch in value):
            raise _Invalid('worktree', value)
        return value

    def pr(self, *fallbacks):
        value = self.row.get('pr')
        for fallback in fallbacks:
            if value is None:
                value = fallback
        if not _posint(value):
            raise _Invalid('pr', value)
        return value

    def stack(self):
        """The start row's stack object ({parent, base}) or None."""
        value = self.row.get('stack')
        if value is None:
            return None
        if (not isinstance(value, dict) or not _posint(value.get('parent'))
                or not isinstance(value.get('base'), str) or not _BRANCH.fullmatch(value['base'])):
            raise _Invalid('stack', value)
        return value

    def foreign(self):
        """The card's repo when it names one other than the home repo, else None."""
        card_repo = self.row.get('repo')
        home = (self.config.get('board') or {}).get('repo')
        if card_repo and str(card_repo).lower() != str(home or '').lower():
            return card_repo
        return None

    def checkout(self):
        """(root, config) of the card's repo: the home root and config, or the listed checkout's."""
        if self._checkout is None:
            repo = self.foreign()
            if repo is None:
                self._checkout = (str(self.d.root), self.config)
            else:
                def load(root):
                    from .loop import config_loader
                    return config_loader(root, run=self.d.run)()
                found = _repos.resolve(self.d.root, self.config, repo, load)
                if found.error:
                    raise _Fail(found.error)
                self._checkout = (found.root, found.config)
        return self._checkout

    def repo(self):
        value = self.foreign() or (self.config.get('board') or {}).get('repo')
        if not isinstance(value, str) or not _REPO.fullmatch(value) or value.startswith('-'):
            raise _Invalid('repo', value)
        return value

    def models_patch(self, strict=True):
        """The note's models. A provider implementor is recorded as `<provider>:<model>` by the action that runs
        it; any other action leaves that record as it is, so the planner's Claude model never replaces it."""
        models = self.row.get('models')
        if not isinstance(models, dict):
            if strict:
                raise _Invalid('models', models)
            return {}
        d = resolver.resolve(self.config, dict(self.row, action='continue_implementor'), self.checkout()[1])
        if d.runner == resolver.PROVIDER_IMPLEMENTOR:
            models = {k: v for k, v in models.items() if k != 'implementor'}
            if self.row.get('action') in resolver.IMPLEMENT and d.model is not None:
                models['implementor'] = '%s:%s' % (d.provider, d.model)
        patch = {'models': models}
        if self.row.get('escalated'):
            patch.update(escalated=True, escalated_at_round=self.row.get('round') or 0)
        return patch

    # steps --------------------------------------------------------------------------------------------
    def soft(self, name, *args, **kw):
        for arg in args:
            text = str(arg)
            if text.startswith('-') and text not in _FLAGS:
                raise _Invalid('argument', text)
        if name == 'worktree.sh' and self.foreign():
            root = self.checkout()[0]   # a card of another repo: its worktrees are made in that checkout
            kw['env'] = dict(kw.get('env') or {}, FLEET_ROOT=root)
            return self.d.run(root, name, *args, **kw)
        return self.d.run(self.d.root, name, *args, **kw)

    def step(self, name, *args, **kw):
        result = self.soft(name, *args, **kw)
        if result.timed_out:
            raise _Fail(name + ' timed out')
        if result.rc != 0:
            raise _Fail(_first_line(result.stderr) or '%s exited %d' % (name, result.rc))
        return result

    def note(self):
        data = _json(self.step('note.sh', 'get', self.n).stdout)
        if not isinstance(data, dict):
            raise _Fail('note.sh get printed no manager note')
        stale = {key: None for key in ('stuck', 'stuck_released') if data.get(key)}
        if stale and not self._released:
            # A person released this card's stuck finding, or the card was resolved some other way: the first
            # action that reads its note ends the exemption and drops the stale stuck note (no extra call on the
            # normal path).
            self._released = True
            self.merge_soft(stale)
        return data

    def _file(self, text):
        self._files += 1
        path = Path(self.tmp) / ('%d-%d' % (self.n, self._files))
        path.write_text(text if isinstance(text, str) else json.dumps(text))
        return str(path)

    def merge(self, patch):
        self.step('note.sh', 'merge', self.n, self._file(patch))

    def warn(self, message):
        self.d.state.event('warning', card=self.n, message=message)

    def merge_soft(self, patch):
        try:
            self.merge(patch)
        except _Fail as exc:
            self.warn('note write failed: ' + str(exc))

    def comment(self, text):
        self.step('board-comment.sh', self.n, self._file(text))

    def comment_soft(self, text):
        try:
            self.comment(text)
        except _Fail as exc:
            self.warn('comment failed: ' + str(exc))

    def failure_patch(self, message):
        """The counter patch for one more failed action, or {} when the note cannot be read: writing
        `action_failures: 1` over an unknown count could reset it, so the next cycle replans instead."""
        try:
            count = self.note().get('action_failures') or 0
        except _Fail as exc:
            self.warn('could not read the note to count the failure: ' + str(exc))
            return {}
        return {'action_failures': (count if isinstance(count, int) else 0) + 1, 'last_action_error': message}

    def move(self, state_name):
        self.step('board-move.sh', self.n, state_name)


class _Run:
    """One launched role: what finish() needs to check its report and, once, to re-dispatch it."""

    def __init__(self, c, action, dispatch, role, prompt, **kw):
        self.c, self.action, self.dispatch, self.role = c, action, dispatch, role
        self.prompt = self.base_prompt = prompt
        self.stage_args, self.attempt = [], 1
        self.round = self.sha = self.stage = self.conflict = self.prior = None
        self.__dict__.update(kw)

    @property
    def script(self):
        """A provider script runs this role: its stdout is one JSON object and it posts its own report."""
        return self.dispatch.runner in _SCRIPT_RUNNERS or self.provider_implementor

    @property
    def provider_implementor(self):
        return self.dispatch.runner == resolver.PROVIDER_IMPLEMENTOR


_PREDATES_LINE = 'skipped: the latest report predates the PR head'


def _parse_time(text):
    """A UTC ISO-8601 timestamp (`2026-03-01T12:00:00Z`, optional fraction or +00:00) as an aware datetime."""
    text = text.strip().replace('Z', '+00:00')
    value = datetime.datetime.fromisoformat(re.sub(r'(\.\d{1,6})\d*', r'\1', text))
    return value if value.tzinfo else value.replace(tzinfo=datetime.timezone.utc)


# `epic` comes last wherever it appears: an epic's intent and design are Markdown that may hold any `## ` heading
_SECTIONS = {
    'implementor': ('number', 'title', 'body', 'acceptance', 'open_cards', 'project_rules', 'worktree', 'branch', 'note', 'config',
                    'scripts', 'epic'),
    'reviewer': ('number', 'body', 'acceptance', 'open_cards', 'pr', 'diff', 'report', 'worktree', 'config', 'round',
                 'prev_sha', 'findings', 'scripts', 'epic'),
    'fixer': ('number', 'title', 'body', 'acceptance', 'open_cards', 'pr', 'worktree', 'findings', 'config',
              'scripts', 'epic'),
    'stage-reviewer': ('number', 'body', 'acceptance', 'pr', 'diff', 'report', 'worktree', 'config', 'stage_name',
                       'brief', 'round', 'prev_sha', 'findings', 'scripts', 'post'),
    'checker': ('number', 'title', 'body', 'acceptance', 'mode', 'open_cards', 'entry', 'filed_by', 'all_cards',
                'checkout', 'scripts', 'instructions', 'working_rules', 'config', 'epic'),
    'merger': ('number', 'title', 'pr', 'mode', 'pr_head', 'merge_commit', 'refusal', 'persona', 'persona_hash', 'config',
               'scripts'),
    # the paths first: the card, the reports and the design are Markdown that may hold any `## ` heading
    'architect': ('number', 'mode', 'design_out', 'checkout', 'title', 'body', 'acceptance', 'pull_request', 'reports',
                  'epic_intent', 'epic_design', 'epic_log', 'siblings', 'scripts', 'instructions', 'config'),
}
_LABELS = {
    'number': 'Card number', 'title': 'Card title', 'body': 'Card body', 'acceptance': 'Acceptance',
    'open_cards': 'Open cards', 'worktree': 'Worktree', 'branch': 'Branch', 'note': 'Manager note', 'config': 'Config', 'scripts': 'Scripts dir',
    'pr': 'PR number', 'diff': 'PR diff', 'report': 'Latest implementor or fixer report', 'round': 'Round',
    'prev_sha': 'Previous review sha (prev_sha)', 'findings': 'Findings', 'stage_name': 'Stage name',
    'brief': 'Stage brief', 'post': 'Posting your report', 'mode': 'Mode', 'pr_head': 'PR head (pr_head)',
    'merge_commit': 'Merge commit (merge_commit)',
    'entry': 'Follow-up entry', 'filed_by': 'Filed by card', 'all_cards': 'Every card on the board',
    'checkout': 'Checkout', 'instructions': 'Instructions', 'working_rules': 'Card-writing rules',
    'refusal': 'Refusal', 'persona': 'Persona', 'project_rules': 'Project rules', 'persona_hash': 'Persona hash',
    'pull_request': 'Pull request', 'reports': 'Role reports', 'epic_intent': 'Epic intent', 'epic_design': 'Epic design',
    'epic_log': 'Epic log', 'siblings': 'Sibling cards', 'design_out': 'Design out', 'epic': 'Epic',
}
DIFF_FILE_LINES = 1500


def role_prompt(role, inputs, tmp=None):
    """The prompt for one role: its inputs (plan-ref-roles.md section 1) as labelled `## <label>` sections, in
    a fixed order. A diff longer than 1500 lines is written to a file under `tmp` and its path is passed."""
    if role not in _SECTIONS:
        raise ValueError('unknown role: %r' % (role,))
    parts = []
    for key in _SECTIONS[role]:
        value = inputs.get(key)
        if value is None:
            continue
        label = _LABELS[key]
        if key == 'diff' and len(str(value).splitlines()) > DIFF_FILE_LINES:
            fd, path = tempfile.mkstemp(suffix='.diff', dir=tmp)
            with os.fdopen(fd, 'w') as handle:
                handle.write(value)
            label, value = 'PR diff file (the diff has over %d lines; read it from this path)' % DIFF_FILE_LINES, path
        elif not isinstance(value, str):
            value = value if isinstance(value, int) and not isinstance(value, bool) else json.dumps(
                value, indent=2, sort_keys=True)
        parts.append('## %s\n%s' % (label, value))
    return '\n\n'.join(parts) + '\n'


_RULES = (
    ('missing section: ## Status',
     'Every report contains `## Status`.'),
    ('missing section: ## Findings',
     'Every report contains `## Findings`.'),
    ('missing section: ## For the card',
     'Every report contains `## For the card`.'),
    ('unknown status: <word>',
     '`## Status` is one word: `done`, `blocked`, `clean` or `findings`.'),
    ('role <role> does not allow status: <word>',
     '`done` and `blocked` are for the implementor and fixer; `clean` and `findings` are for the reviewer and the stage-reviewer.'),
    ('expected exactly one VERIFIED: line, found <N>',
     'There is exactly one `VERIFIED:` line.'),
    ('VERIFIED line needs a backticked command and an integer after ->',
     'The command sits between backticks, the arrow is `->` or `→`, and the first token after the arrow is an integer ending at whitespace or the line end.'),
    ('bug entry needs title, repro, expected, observed',
     'Each Bugs found line has all four parts.'),
    ('role <role> requires ## <section>',
     'Role sections: implementor `## PR`; fixer `## PR` and `## Resolutions`; reviewer `## Acceptance map`, `## Mutation` and `## Claim check`; the stage-reviewer has none.'),
    ('duplicate section: ## <heading>',
     'Any heading appears at most once.'),
    ('## Status must be one line, extra line: <line>',
     '`## Status` holds exactly one non-blank line.'),
    ('malformed finding line: <line>',
     'Every non-blank `## Findings` line is `- [Critical] <text>`, `- [Important] <text>` or `- [Minor] <text>`, with that exact spelling and one space after `-`, or exactly `- none`.'),
    ('## Findings needs "- none" or at least one "- [Critical|Important|Minor] <text>" line',
     '`## Findings` needs one of the two forms.'),
    ('## Findings mixes "- none" with findings',
     '`## Findings` uses one of the two forms, never both.'),
    ('empty sub-list: Out of scope:',
     'An `Out of scope:` header needs at least one entry.'),
    ('empty sub-list: Bugs found:',
     'A `Bugs found:` header needs at least one entry.'),
    ('stray list line in ## For the card (sub-list entries follow their header or the previous entry directly, unindented): <line>',
     'Entries are unindented `- ` lines directly under the header or the previous entry. A blank or text line ends the list. A `- ` line after that blank line, or an indented `  - ` line inside a list, is an error.'),
    ('bug repro must be a backticked command: <title>',
     "A bug's repro is backticked."),
    ('out of scope entry needs <title> :: <detail>: <entry>',
     "An Out of scope entry needs ` :: ` with a non-empty title and detail. The detail must hold a backticked check command or the words `no testable check`. Write the command before any other backticked text: the first non-blank backticked span becomes the follow-up card's Acceptance bullet. With the words, the card is filed in Backlog for a person to triage."),
    ('out of scope entry needs a backticked check command or the words no testable check: <entry>',
     'The detail holds a backticked command a person can run to check the work, written before any other backticked text, or the words `no testable check`.'),
    ('malformed ## Acceptance map line: <line>',
     'Acceptance map lines are split on the last ` -> `; the target is `<file>::<test name>`, `UNMAPPED`, `DOCS <path>`, ``CHECKED: `<command>` `` or `NOT_APPLICABLE: <reason>`.'),
    ('malformed ## Mutation line: <line>',
     'Mutation is exactly one line: `killed: <n> survived: <n> invalid: <n>` or `skipped: review.mutation is off`.'),
    ('## Mutation needs exactly one "killed: <n> survived: <n> invalid: <n>" or "skipped: review.mutation is off" line',
     'Mutation is exactly one line of the two forms.'),
    ('## Claim check command must be one backticked command: <value>',
     'The Claim check `command:` holds one backticked command.'),
    ('## Claim check matches must be yes or no: <value>',
     'The Claim check `matches:` is `yes` or `no`.'),
    ('malformed ## Claim check line: <line>',
     'Claim check holds only the lines `claim:`, `command:`, `result:` and `matches:`, or only the skipped line.'),
    ('## Claim check needs one each of claim:, command:, result: and matches:, or only "skipped: review.verify_claim is off"',
     'Claim check has each of the four keys once, or only the skipped line.'),
    ('malformed ## Resolutions line (want - <finding> :: fixed | not fixed: <why>): <line>',
     'One line per input finding. The finding and its outcome are split at the first ` :: ` followed by `fixed` or `not fixed: <why>`, and `<why>` is non-empty.'),
    ('role <role> requires a PR number (#<n>) in ## PR unless status is blocked',
     "The implementor's and fixer's `## PR` holds `#<number>` unless Status is `blocked`."),
    ('status clean needs zero Critical and Important findings, found <n>',
     "The reviewer's and the stage-reviewer's `clean` means zero Critical and zero Important findings."),
    ('status findings needs at least one Critical or Important finding',
     "The reviewer's and the stage-reviewer's `findings` means at least one Critical or Important finding."),
    ('role reviewer requires at least one ## Acceptance map entry',
     "The reviewer's Acceptance map has at least one entry."),
    ('role fixer requires at least one ## Resolutions entry',
     "The fixer's Resolutions has at least one entry."),
    ('status not_reproducible needs no commits since the reviewed head, found <n>', 'A fixer that committed '
     'anything reports `done` or `blocked`; `not_reproducible` is only for a fixer that committed nothing.'),
    ('checker status <s> is not allowed in mode <m>',
     'In mode `check` the status is `go`, `needs`, `built` or `stale`; in mode `draft` it is `duplicate`, `fixed` or `drafted`.'),
    ('checker report needs ## <section> for status <s>',
     '`needs` needs `## Card`; `built` needs `## Evidence`; `stale` needs `## What changed`; `fixed` needs `## Evidence`; `drafted` needs `## Why`, `## Proposed scope` and `## Proposed acceptance`.'),
    ('## Card must hold exactly one card number (#<n>)',
     '`## Card` names exactly one card, as `#<n>`.'),
    ('## Proposed scope and ## Proposed acceptance must both be present or both absent',
     'A `stale` report gives both `## Proposed scope` and `## Proposed acceptance`, or neither.'),
    ('## Proposed acceptance has no bullet',
     '`## Proposed acceptance` holds at least one `- ` bullet.'),
    ('## Proposed scope names no repository path',
     'The proposed scope must name at least one repository path, or the card could never start.'),
    ('## Evidence has no entry',
     '`## Evidence` holds at least one entry.'),
    ('## Evidence item must be an acceptance item number',
     'Each `built` evidence line starts with the 1-based number of an acceptance item.'),
    ('malformed ## Evidence line (want - <number> :: `<command>` :: <output>): <line>',
     'A `built` evidence line is ``- <number> :: `<command>` :: <one line of output>``.'),
    ('malformed ## Evidence line (want - `<command>` :: <output>): <line>',
     'A `fixed` evidence line is ``- `<command>` :: <one line of output>``.'),
)


def _rule_pattern(template):
    return re.compile(r'(?s)' + '.*'.join(re.escape(p) for p in re.split(r'<[^>]*>', template)))


_RULE_TABLE = tuple((_rule_pattern(t), rule) for t, rule in _RULES)
_REJECTED = ('Your previous report was rejected by the manager: %s\nThe rule: every report contains ## Status, '
             '## Findings, ## For the card, and exactly one line of the form VERIFIED: `<command>` -> <integer> '
             '<what it counts>.')


def rejection_text(lines):
    """The re-dispatch text: every parse-report line quoted exactly, each followed by its rule (the retired
    manager agent's rule 3.3)."""
    quoted = []
    for line in lines:
        message = line[len('parse-report: '):] if line.startswith('parse-report: ') else line
        rule = next((r for pattern, r in _RULE_TABLE if pattern.fullmatch(message)), None)
        quoted.append(line + ('\n' + rule if rule else ''))
    return _REJECTED % '\n'.join(quoted)


def _allow_stop_check(session):
    """A cancel with a short grace period still leaves a provider implementor time for the guard's post-run
    check. A grace of 0 (a second Ctrl-C) stays an immediate kill."""
    cancel = session.cancel
    session.cancel = lambda grace: cancel(max(grace, _STOP_CHECK_GRACE) if grace > 0 else grace)


class CardDriver:
    def __init__(self, root, config_loader, state, run=scripts.run, roles=_roles, ledger=None,
                 clock=time.time, gh=_gh, git=_git, env=None, log_dir=None, plugin_dir=None):
        self.root = Path(root)
        self.config_loader = config_loader
        self.state = state
        self.run = run
        self.roles = roles
        self.ledger = ledger
        self.clock = clock
        self.gh = gh
        self.git = git
        self.env = env if env is not None else {}
        self.log_dir = Path(log_dir) if log_dir else paths.log_dir() / 'sessions'
        self.plugin_dir = Path(plugin_dir) if plugin_dir else scripts.SCRIPTS_DIR.parent
        self._runs = {}

    def record_ignored_checks(self, card, entries):
        """Append the checks a merge went past (merge.ignore_checks) to the card's note.

        Each entry is {name, reason, until, state?} as the planner's ignored_checks lists it; the note
        keeps {name, reason, until, at}, plus `state` when the entry carries a valid one ("red" or
        "pending"). A malformed entry raises ValueError and nothing is written.
        """
        if not _posint(card):
            raise ValueError('invalid card number: %r' % (card,))
        at = _iso(self.clock())
        added = []
        for entry in entries or ():
            if not isinstance(entry, dict):
                raise ValueError('invalid ignored check: %r' % (entry,))
            for key in ('name', 'reason', 'until'):
                if not isinstance(entry.get(key), str) or not _CLEAN.fullmatch(entry[key]):
                    raise ValueError('invalid ignored check %s: %r' % (key, entry.get(key)))
            try:
                if not re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}', entry['until']):
                    raise ValueError(entry['until'])
                time.strptime(entry['until'], '%Y-%m-%d')
            except ValueError:
                raise ValueError('invalid ignored check until: %r' % (entry['until'],))
            kept_entry = {'name': entry['name'], 'reason': entry['reason'], 'until': entry['until'], 'at': at}
            if entry.get('state') in ('red', 'pending'):
                kept_entry['state'] = entry['state']
            added.append(kept_entry)
        if not added:
            return
        tmp = tempfile.mkdtemp(prefix='fleet-driver-')
        try:
            ctx = _Ctx(self, {'number': card}, self.config_loader(), tmp)
            kept = ctx.note().get('ignored_checks') or []
            ctx.merge({'ignored_checks': list(kept) + added})
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def begin_merger(self, card, mode, detail):
        """Start the merger after the lane merged (`merged`) or was refused (`refused`); `detail` is the lane's
        {pr, head, reason, required_check?}. Runs the same flow as the planner's after_merge / merge_refusal
        action and returns its state.Action (`action.session` is None when no session was started)."""
        action = _MERGER_ACTION.get(mode)
        if action is None:
            raise ValueError('unknown merger mode: %r' % (mode,))
        detail = dict(detail) if isinstance(detail, dict) else {}
        row = {'number': card, 'action': action, 'state': 'merging', 'pr': detail.get('pr'),
               'head_sha': detail.get('head'), 'merger_detail': detail, 'declared_paths': []}
        return self.begin(row).action

    def begin(self, candidate):
        action_name = candidate.get('action')
        if action_name == 'merge':
            raise ValueError('merge is handled by the merge lane')
        if action_name not in SCRIPT_ACTIONS and action_name not in ROLE_ACTIONS:
            raise ValueError('unknown card action: %r' % (action_name,))
        config = self.config_loader()
        row = dict(candidate)
        number = row.get('number')
        from .loop import row_provider
        action = Action(card=number, action=action_name, column=row.get('state'), role=_ROLE_OF.get(action_name),
                        provider=row_provider(self.root, config, row, self.run),
                        paths=list(row.get('declared_paths') or []),
                        started_at=self.clock(), started_mono=time.monotonic(),
                        stage=(row['stage'].get('name') if isinstance(row.get('stage'), dict) else row.get('stage')),
                        review_pass=row.get('pass') if _posint(row.get('pass')) else None,
                        epic=row.get('epic') if _posint(row.get('epic')) else None,
                        kind='role' if action_name in ROLE_ACTIONS else 'script')
        if not _posint(number):
            self.state.event('action_failed', card=number, action=action_name, error='invalid number: %s' % (number,))
            return Started('done', action)
        # The card is the supervisor's while the action runs: State.end removes its marker unless another
        # process group's (a script-only action's empty marker, a session's own pgid marker).
        action.marker = _markers.path(self.root, (config.get('board') or {}).get('dir'), number)
        self.state.begin(action)
        outcome = None
        tmp = None
        ctx = None
        try:
            tmp = tempfile.mkdtemp(prefix='fleet-driver-')
            ctx = _Ctx(self, row, config, tmp)
            ctx.action = action
            try:
                outcome = getattr(self, '_do_' + action_name)(ctx)
            except _Fail as exc:
                self._failed(ctx, action_name, str(exc))
        except BaseException:
            self.state.end(number, action)
            raise
        finally:
            if tmp is not None and outcome != 'session':
                shutil.rmtree(tmp, ignore_errors=True)
        if outcome == 'session':
            return Started('session', action)
        self.state.end(number, action)
        if ctx is not None and ctx.reached_done:
            self._cleanup_done()
        return Started('done', action)

    def _cleanup_done(self):
        """Remove the worktrees of done cards, once, after the card's marker is released. A failure is only a
        warning: the card is already done."""
        try:
            result = self.run(self.root, 'cleanup-done.sh')
        except Exception as exc:  # noqa: BLE001
            self.state.event('warning', message='cleanup-done.sh failed: ' + str(exc))
            return
        if result.timed_out or result.rc != 0:
            self.state.event('warning', message='cleanup-done.sh failed: ' + (
                'timed out' if result.timed_out else _first_line(result.stderr) or 'exited %d' % result.rc))

    @staticmethod
    def _check_failure(message):
        """A failed premise check's error text: the first line of the cause, and how the owner skips the check."""
        if message.startswith(_CHECK_FAILED_PREFIX):
            return message
        return _CHECK_FAILED % (_first_line(message) or 'the check ended without a verdict')

    def _failed(self, ctx, action_name, message):
        if action_name == 'record_epic':
            self.state.event('action_failed', card=ctx.n, action=action_name, error=message)
            return self._record_failed(ctx, message)
        if action_name == 'check_premise':
            message = self._check_failure(message)
            self.state.count_premise('failed')
        self.state.event('action_failed', card=ctx.n, action=action_name, error=message)
        if action_name in _UNCOUNTED:
            return
        try:
            patch = ctx.failure_patch(message)
            if patch:
                ctx.merge(patch)
                if action_name == 'draft_followup':
                    self._draft_gave_up(ctx, patch.get('action_failures'))
        except _Fail as exc:
            ctx.warn('could not count the failure: ' + str(exc))

    def _draft_gave_up(self, c, count):
        """A follow-up draft that failed `review.max_rounds` times in a row stays as it was filed: the card's
        draft is marked failed (the planner no longer plans it) and one comment says so."""
        limit = (c.config.get('review') or {}).get('max_rounds')
        limit = limit if _posint(limit) else 3
        if not isinstance(count, int) or count < limit:
            return
        c.step('premise.sh', 'set-followup', c.n, 'failed')
        c.comment_soft('Follow-up draft failed after %d attempts; left as filed. A person writes the criteria and '
                       'moves it to Ready.' % count)

    # role actions ---------------------------------------------------------------------------------------
    def _do_start(self, c):
        branch, worktree = c.branch(), c.worktree()
        c.attempts_before = 0
        patch = {'state': 'in_progress', 'branch': branch, 'worktree': worktree, 'round': 0,
                 'implementor_attempts': 1, 'cancelled': None}
        patch.update(c.models_patch())
        stack = c.stack()
        if stack is None:
            c.step('worktree.sh', 'create', c.n, branch, worktree)
        else:
            c.step('worktree.sh', 'create', c.n, branch, worktree, stack['base'])
            head = self.git(self.root, 'rev-parse', '--verify', 'refs/remotes/origin/%s^{commit}' % stack['base'])
            start = head.stdout.strip()
            if head.timed_out or head.rc != 0 or not re.fullmatch(r'[0-9a-f]{40}', start):
                raise _Fail('could not read origin/%s for the stacked start' % stack['base'])
            patch['stack'] = {'parent': stack['parent'], 'base': stack['base'], 'start': start, 'attention': None}
        c.move('in_progress')
        c.merge(patch)
        return self._dispatch_role(c, prior='in_progress')

    def _do_continue_implementor(self, c):
        branch, worktree = c.branch(), c.worktree()
        attempts = c.note().get('implementor_attempts')
        c.attempts_before = attempts if isinstance(attempts, int) else 0
        patch = {'implementor_attempts': c.attempts_before + 1, 'branch': branch, 'worktree': worktree,
                 'cancelled': None}
        patch.update(c.models_patch(strict=False))
        c.merge(patch)
        c.step('worktree.sh', 'create', c.n, branch, worktree)
        return self._dispatch_role(c, prior='in_progress')

    def _stack_of(self, c):
        """The card's noted `stack`, read directly so the call log of start_review keeps `route` first."""
        got = scripts.run(self.root, 'note.sh', 'get', c.n, env=self.env)
        data = _json(got.stdout) if got.rc == 0 else None
        if not isinstance(data, dict):
            raise _Fail('note.sh get printed no manager note')
        return data.get('stack')

    def _do_start_review(self, c):
        pr = c.pr()
        stack = self._stack_of(c)
        if stack:
            base = stack.get('base') if isinstance(stack, dict) else None
            if not isinstance(base, str) or not _BRANCH.fullmatch(base):
                raise _Invalid('stack', stack)
            edit = self.gh(self.root, 'pr', 'edit', str(pr), '--repo', c.repo(), '--base', base)
            if edit.timed_out or edit.rc != 0:
                raise _Fail('could not retarget PR %s to %s: %s' % (
                    pr, base, 'timed out' if edit.timed_out else _first_line(edit.stderr) or 'gh exited %d' % edit.rc))
        c.step('review-stages.sh', 'route', c.n, pr)
        c.move('in_review')
        c.merge({'state': 'in_review', 'round': 1, 'pr': pr})
        return self._dispatch_role(c, prior='in_review')

    def _do_review(self, c):
        return self._dispatch_role(c, prior=c.row.get('state'))

    _do_review_stage = _do_review

    def _do_fix(self, c):
        branch, worktree = c.branch(), c.worktree()
        conflict = c.row.get('findings')
        if self._labelled(conflict):
            conflict = None
            c.merge({'branch': branch, 'worktree': worktree})
        elif conflict:
            if not isinstance(conflict, list) or not all(
                    isinstance(f, dict) and f.get('severity') in _SEVERE + ('Minor',) and isinstance(f.get('text'), str)
                    for f in conflict):
                raise _Invalid('findings', conflict)
            conflict = [{'severity': f['severity'], 'text': f['text']} for f in conflict]
        else:
            conflict = None
            c.merge({'branch': branch, 'worktree': worktree})
        c.step('worktree.sh', 'create', c.n, branch, worktree)
        return self._dispatch_role(c, prior=c.row.get('state'), conflict=conflict)

    def _do_check_premise(self, c):
        """Run the premise check: a session with a shell, in a throwaway checkout of the default branch."""
        return self._launch_checker(c, self._read_card(c), 'check')

    def _do_draft_followup(self, c):
        """Draft a follow-up filed in Backlog: the same session in mode `draft`, given the entry and every card."""
        card = self._read_card(c)
        record = card.get('followup')
        if not (isinstance(record, dict) and record.get('draft') == 'pending' and isinstance(record.get('entry'), dict)):
            raise _Fail('card #%d has no follow-up awaiting a draft' % c.n)
        return self._launch_checker(c, card, 'draft', record)

    def _launch_checker(self, c, card, mode, record=None):
        data = _json(c.step('worktree.sh', 'premise', c.n).stdout)
        path = data.get('path') if isinstance(data, dict) else None
        head = data.get('head') if isinstance(data, dict) else None
        if not (isinstance(path, str) and os.path.isabs(path) and isinstance(head, str)
                and re.fullmatch(r'[0-9a-f]{40}', head)):
            raise _Fail('worktree.sh premise printed an unexpected result')
        try:
            dispatch = resolver.resolve(c.config, c.row)
            if dispatch is None or dispatch.runner != 'claude':
                raise _Fail('check_premise names no session')
            if dispatch.model is not None and not (isinstance(dispatch.model, str) and _NAME.fullmatch(dispatch.model)):
                raise _Invalid('model', dispatch.model)
            run = _Run(c, c.action, dispatch, 'checker', '', prior='ready' if mode == 'check' else 'backlog',
                       mode=mode, head=head, checkout=path,
                       digest=self._card_digest(card),
                       guard={'.fleet-board.yml': self._hash(self.root / '.fleet-board.yml')})
            try:
                rules_path = self.plugin_dir / 'skills' / 'architect' / 'references' / 'persona.md'
                working_rules = rules_path.read_text()
            except OSError:
                working_rules = None
                self.state.event('warning', card=c.n, message='persona file not found: %s; the premise check '
                                 'prompt has no Card-writing rules' % rules_path)
            inputs = {'number': c.n, 'title': card.get('title'), 'body': card.get('body'),
                      'acceptance': ''.join('%d. %s\n' % (i, a) for i, a in enumerate(card.get('acceptance') or [], 1))
                      or 'none',
                      'mode': run.mode, 'checkout': path,
                      'scripts': str(self.plugin_dir / 'scripts'),
                      'instructions': CHECK_INSTRUCTIONS.read_text(errors='replace'),
                      'working_rules': working_rules, 'config': json.dumps(c.config, indent=2, sort_keys=True),
                      'epic': self._epic_text(c, card, log=True)}
            if mode == 'draft':
                inputs.update(entry=record['entry'], filed_by=record.get('from'),
                              all_cards=self._open_cards(c, with_state=True, closed=True))
            else:
                inputs['open_cards'] = self._open_cards(c, with_state=True)
            run.prompt = run.base_prompt = role_prompt('checker', inputs, c.tmp)
            run.attempts_before = None
            self._launch(run)
        except BaseException:
            self._remove_checkout(c, path)
            raise
        return 'session'

    def _do_record_epic(self, c):
        """Record a merged child of an epic: read its pull request, then run the record session in a throwaway
        checkout of the default branch. A closed pull request is logged as skipped with no session; an open or
        unreadable one writes nothing and is planned again."""
        epic = c.row.get('epic')
        if not _posint(epic):
            raise _Fail('record_epic names no epic: %r' % (epic,))
        m = _PR_URL.match(str(c.row.get('pr_url') or ''))
        if not m:
            raise _Fail('C%d has no pull request link to record' % c.n)
        repo, pr = m.group(1), int(m.group(2))
        got = self.gh(self.root, 'pr', 'view', str(pr), '--repo', repo, '--json', 'state,mergeCommit')
        data = _json(got.stdout) if not got.timed_out and got.rc == 0 else None
        if not isinstance(data, dict) or not isinstance(data.get('state'), str):
            why = 'timed out' if got.timed_out else _first_line(got.stderr) or 'no JSON'
            self.state.event('epic', card=c.n, message='E%d: C%d not recorded this cycle: pull request #%d could not '
                                                       'be read (%s)' % (epic, c.n, pr, why))
            return None
        if data['state'] == 'CLOSED':
            c.step('epic.sh', 'record', epic, c.n, c._file({'skipped': 'pull request was closed without merging', 'pr': pr}))
            self.state.event('epic', card=c.n, message='E%d: C%d skipped: pull request #%d was closed without '
                                                       'merging' % (epic, c.n, pr))
            return None
        if data['state'] != 'MERGED':
            self.state.event('epic', card=c.n, message='E%d: C%d not recorded this cycle: pull request #%d is %s'
                                                       % (epic, c.n, pr, _first_line(data['state'].lower())))
            return None
        merge = (data.get('mergeCommit') or {}).get('oid') if isinstance(data.get('mergeCommit'), dict) else None
        merge = merge if isinstance(merge, str) and re.fullmatch(r'[0-9a-f]{40}', merge) else None
        view = _json(c.step('epic.sh', 'read', epic).stdout)
        rev = view.get('design_rev') if isinstance(view, dict) else None
        if not (isinstance(rev, int) and not isinstance(rev, bool) and rev >= 0):
            raise _Fail('epic.sh read printed no epic E%d' % epic)
        card = self._read_card(c)
        siblings, sibling_text = self._record_siblings(c, view)
        out = _json(c.step('worktree.sh', 'epic', c.n).stdout)
        path = out.get('path') if isinstance(out, dict) else None
        head = out.get('head') if isinstance(out, dict) else None
        if not (isinstance(path, str) and os.path.isabs(path) and isinstance(head, str)
                and re.fullmatch(r'[0-9a-f]{40}', head)):
            raise _Fail('worktree.sh epic printed an unexpected result')
        design_out = self.log_dir / 'epic-record' / ('%d-%d.md' % (c.n, int(self.clock() * 1000)))
        try:
            dispatch = resolver.resolve(c.config, c.row)
            if dispatch is None or dispatch.runner != 'claude':
                raise _Fail('record_epic names no session')
            if dispatch.model is not None and not (isinstance(dispatch.model, str) and _NAME.fullmatch(dispatch.model)):
                raise _Invalid('model', dispatch.model)
            design_out.parent.mkdir(parents=True, exist_ok=True)
            run = _Run(c, c.action, dispatch, 'architect', '', mode='record', head=head, checkout=path, epic=epic,
                       rev=rev, pr=pr, merge_commit=merge, siblings=siblings, design_out=str(design_out),
                       guard={'.fleet-board.yml': self._hash(self.root / '.fleet-board.yml')})
            inputs = {'number': c.n, 'title': card.get('title'), 'body': card.get('body'),
                      'acceptance': ''.join('%d. %s\n' % (i, a) for i, a in enumerate(card.get('acceptance') or [], 1))
                      or 'none',
                      'mode': 'record',
                      'pull_request': '#%d, merged as %s' % (pr, merge or 'an unknown commit'),
                      'reports': self._role_reports(card),
                      'epic_intent': 'E%d: %s\n\n%s' % (epic, _first_line(str(view.get('title') or '')),
                                                       view.get('intent') or 'none'),
                      'epic_design': 'revision %d\n\n%s' % (rev, view.get('design') or 'none'),
                      'epic_log': self._epic_log_text(view.get('log')),
                      'siblings': sibling_text, 'design_out': str(design_out), 'checkout': path,
                      'scripts': str(self.plugin_dir / 'scripts'),
                      'instructions': RECORD_INSTRUCTIONS.read_text(errors='replace'),
                      'config': json.dumps(c.config, indent=2, sort_keys=True)}
            run.prompt = run.base_prompt = role_prompt('architect', inputs, c.tmp)
            run.attempts_before = None
            self._launch(run)
        except BaseException:
            self._remove_checkout(c, path)
            self._drop_design_out(str(design_out))
            raise
        return 'session'

    @staticmethod
    def _drop_design_out(path):
        try:
            os.unlink(path)
        except OSError:
            pass

    @staticmethod
    def _role_reports(card):
        """Every role report on the card (a comment with `## Status` and a VERIFIED: line), oldest first, each
        under its author line."""
        out = []
        for comment in card.get('comments') or []:
            body = comment.get('body') if isinstance(comment, dict) else None
            if isinstance(body, str) and re.search(r'(?m)^## Status', body) and re.search(r'(?m)^VERIFIED:', body):
                out.append('From %s at %s:\n%s' % (_first_line(str(comment.get('author') or 'unknown')),
                                                    _first_line(str(comment.get('created_at') or 'an unknown time')),
                                                    body.strip('\n')))
        return '\n\n'.join(out) or 'none'

    @staticmethod
    def _epic_log_text(log):
        lines = []
        for entry in log if isinstance(log, list) else []:
            if not isinstance(entry, dict) or not _posint(entry.get('card')):
                continue
            if entry.get('skipped'):
                lines.append('C%d: skipped: %s' % (entry['card'], _first_line(str(entry['skipped']))))
            elif entry.get('unrecorded'):
                lines.append('C%d: not recorded' % entry['card'])
            else:
                lines.append('C%d: %s' % (entry['card'], _first_line(str(entry.get('built') or ''))))
                lines += ['  - decision: %s' % _first_line(str(d)) for d in entry.get('decisions') or []]
                lines += ['  - departure: %s' % _first_line(str(d)) for d in entry.get('departures') or []]
        return '\n'.join(lines) or 'none'

    def _record_siblings(self, c, view):
        """The epic's children that have not started (Backlog or Ready, no pull request), as a set of numbers and as
        the prompt text: `C<n> <state> <title>`, its Scope and its numbered acceptance."""
        numbers, blocks = set(), []
        for child in view.get('children') or []:
            n = child.get('number') if isinstance(child, dict) else None
            if not _posint(n) or n == c.n or child.get('state') not in _RECORD_STATES or child.get('pr_url'):
                continue
            card = self._premise_card(c, n)
            if card is None or card.get('state') not in _RECORD_STATES or card.get('pr_url'):
                continue
            numbers.add(n)
            acceptance = ''.join('%d. %s\n' % (i, a) for i, a in enumerate(card.get('acceptance') or [], 1)) or 'none\n'
            blocks.append('C%d %s %s\nScope:\n%s\nAcceptance:\n%s' % (
                n, card.get('state'), _first_line(str(card.get('title') or '')),
                self._scope_section(card.get('body')) or 'none', acceptance.rstrip('\n')))
        return numbers, '\n\n'.join(blocks) or 'none'

    def _settle_epic(self, c, run, parsed):
        """Write the record: post the report, then one `epic.sh record` (with the revised design when there is one,
        refused when the design moved since launch), then mark each affected sibling for a recheck. Its follow-up
        lines are ignored: a record files nothing. A failure here counts on the epic (_failed)."""
        try:
            c.comment(Path(run.report_file).read_text())
        except (OSError, _Fail) as exc:
            c.warn('record report not posted: %s' % exc)
        record = {'pr': run.pr, 'merge_commit': run.merge_commit, 'built': parsed.get('built') or '',
                  'decisions': parsed.get('decisions') or [], 'departures': parsed.get('departures') or [],
                  'intent': parsed.get('intent')}
        args = [run.epic, c.n, c._file(record), '--expect-rev', run.rev]
        revised = parsed.get('design') == 'revised'
        if revised:
            design = Path(run.design_out)
            if not (design.is_file() and design.stat().st_size > 0):
                raise _Fail('the report says the design is revised, but %s is missing or empty' % design)
            args += ['--design-file', str(design)]
        c.step('epic.sh', 'record', *args)
        self.state.event('epic', card=c.n, message='E%d: C%d recorded%s' % (
            run.epic, c.n, ' (design revision %d)' % (run.rev + 1) if revised else ''))
        for m in parsed.get('affects') or []:
            try:   # the record is written: a failed read leaves this sibling alone, never fails the record
                now = self._premise_card(c, m) if m in run.siblings else None
            except _Fail as exc:
                c.warn('could not read C%d to mark it for a recheck: %s' % (m, exc))
                continue
            if now is not None and (now.get('state') not in _RECORD_STATES or now.get('pr_url')):
                self.state.event('epic', card=c.n, message='E%d: C%d started while the record ran; its premise is '
                                                           'left alone' % (run.epic, m))
                continue
            if m not in run.siblings or now is None:
                self.state.event('epic', card=c.n, message='E%d: C%d is not a sibling that has not started; its '
                                                           'premise is left alone' % (run.epic, m))
                continue
            got = c.soft('premise.sh', 'clear', m)
            if got.timed_out or got.rc != 0:
                c.warn('could not mark C%d for a recheck: %s' % (
                    m, 'timed out' if got.timed_out else _first_line(got.stderr) or 'exit %d' % got.rc))
                continue
            self.state.event('epic', card=c.n, message='E%d: C%d will be checked before it starts' % (run.epic, m))

    def _record_failed(self, c, message):
        """One more failure of this card's record, on the epic's own counter; at the third the epic logs the card
        as unrecorded, which stops it being planned. The card's note, column and action_failures are never touched."""
        epic = c.row.get('epic')
        if not _posint(epic):
            return
        got = c.soft('epic.sh', 'fail', epic, c.n)
        count = got.stdout.strip() if not got.timed_out and got.rc == 0 else ''
        if not count.isdigit():
            c.warn('could not count the record failure of C%d on E%d: %s' % (
                c.n, epic, 'timed out' if got.timed_out else _first_line(got.stderr) or 'exit %d' % got.rc))
            return
        if int(count) < _UNRECORDED_AFTER:
            return
        m = _PR_URL.match(str(c.row.get('pr_url') or ''))
        unrecorded = c.soft('epic.sh', 'record', epic, c.n, c._file({'unrecorded': True, 'pr': int(m.group(2)) if m else None}))
        if unrecorded.timed_out or unrecorded.rc != 0:
            c.warn('could not log C%d as unrecorded in E%d: %s' % (
                c.n, epic, 'timed out' if unrecorded.timed_out else _first_line(unrecorded.stderr) or 'exit %d' % unrecorded.rc))
            return
        self.state.event('epic', card=c.n, message='E%d: C%d not recorded: the record session failed %s times'
                                                   % (epic, c.n, count))

    @staticmethod
    def _card_digest(card):
        """What a check's verdict depends on: the card's state, body, acceptance and dependencies. A comment or a
        note write is not a change."""
        return hashlib.sha256(json.dumps({key: card.get(key) for key in ('state', 'body', 'acceptance', 'blocked_by')},
                                         sort_keys=True).encode()).hexdigest()

    def _remove_checkout(self, c, path):
        try:
            result = c.soft('worktree.sh', 'remove', c.n, path)
        except _Invalid as exc:
            c.warn('premise checkout not removed: ' + str(exc))
            return
        if result.timed_out or result.rc != 0:
            c.warn('premise checkout not removed: ' + ('timed out' if result.timed_out else
                                                       _first_line(result.stderr) or 'exit %d' % result.rc))

    # dispatch ---------------------------------------------------------------------------------------------
    def _read_card(self, c):
        card = _json(c.step('board-read.sh', c.n).stdout)
        if not isinstance(card, dict):
            raise _Fail('board-read.sh printed no card')
        return card

    @staticmethod
    def _latest_report(card, built=False):
        """The newest card comment with `## Status` and a VERIFIED: line and no `## Acceptance map`. With `built`
        (a stage reviewer's input) only an implementor's or fixer's report counts, one with a `## PR` section, so a
        stage's report on the card, another pass's included, never reaches a stage reviewer."""
        for comment in reversed(card.get('comments') or []):
            body = comment.get('body') if isinstance(comment, dict) else None
            if (isinstance(body, str) and re.search(r'(?m)^## Status', body) and re.search(r'(?m)^VERIFIED:', body)
                    and not re.search(r'(?m)^## Acceptance map', body)
                    and (not built or re.search(r'(?m)^## PR', body))):
                return body
        return ''

    def _report_predates_head(self, c, pr, card, built=False):
        """True when the latest report was posted before the PR head's commit. A claim describes the head its
        report was written at, so an older report gives the reviewer nothing to re-check. Unreadable dates
        keep the report, as before."""
        posted = None
        for comment in reversed(card.get('comments') or []):
            body = comment.get('body') if isinstance(comment, dict) else None
            if (isinstance(body, str) and re.search(r'(?m)^## Status', body) and re.search(r'(?m)^VERIFIED:', body)
                    and not re.search(r'(?m)^## Acceptance map', body)
                    and (not built or re.search(r'(?m)^## PR', body))):
                posted = comment.get('created_at')
                break
        head = self.gh(self.root, 'pr', 'view', str(pr), '--repo', c.repo(), '--json', 'commits', '--jq',
                       '.commits[-1].committedDate')
        if posted is None or head.timed_out or head.rc != 0:
            return False
        try:
            return _parse_time(posted) < _parse_time(head.stdout.strip())
        except (ValueError, TypeError):
            return False

    @staticmethod
    def _severe(findings):
        return [dict({'severity': f['severity'], 'text': f.get('text', '')},
                     **({'reviewer': f['reviewer']} if isinstance(f.get('reviewer'), str) else {}))
                for f in (findings or []) if isinstance(f, dict) and f.get('severity') in _SEVERE]

    @classmethod
    def _labelled(cls, findings):
        """The plan row's findings when they are review findings (each names its reviewer), else [].
        A merge-conflict row's findings name no reviewer."""
        if not isinstance(findings, list) or not findings or not all(
                isinstance(f, dict) and isinstance(f.get('reviewer'), str) for f in findings):
            return []
        return cls._severe(findings)

    @staticmethod
    def _lines(findings):
        return '\n'.join('- [%s] %s%s' % (f['severity'], '(%s) ' % f['reviewer'] if f.get('reviewer') else '', f['text'])
                         for f in findings) or 'none'

    def _dispatch_role(self, c, prior=None, conflict=None):
        """Launch the role for the action `c` just prepared and record it as `action.session`."""
        name = c.row['action']
        role = _ROLE_OF[name]
        dispatch = resolver.resolve(c.config, c.row, c.checkout()[1] if role == 'implementor' else None)
        stage = c.row.get('stage') if name == 'review_stage' else None
        if name == 'review_stage' and not isinstance(stage, dict):
            raise _Invalid('stage', stage)
        if dispatch is None or (dispatch.runner == 'claude' and not dispatch.agent):
            raise _Fail('%s names no agent' % name)
        rules = None
        provider_run = dispatch.runner == resolver.PROVIDER_IMPLEMENTOR
        if role == 'implementor':
            try:
                if provider_run and dispatch.escalated and dispatch.model is None:
                    raise self._no_next_model(c, dispatch.provider)
                rules = self._implementor_rules(c)
            except _Attention as exc:
                self._role_attention(c, role, str(exc))
                return 'attention'
        for field, value in (('agent', dispatch.agent), ('model', dispatch.model)):
            if value is not None and not (isinstance(value, str) and _NAME.fullmatch(value)):
                raise _Invalid(field, value)
        prior = c.state_name(prior) if prior in c.states() else None
        run = _Run(c, c.action, dispatch, role, '', prior=prior, conflict=conflict,
                   stage=stage if stage is None else self._stage_name(stage))
        note = c.note()
        card = self._read_card(c)
        epic = self._epic_text(c, card) if role in ('implementor', 'reviewer', 'fixer') else None
        inputs = {'number': c.n, 'title': card.get('title'), 'body': card.get('body'),
                  'acceptance': ''.join('- %s\n' % a for a in card.get('acceptance') or []) or 'none',
                  'config': json.dumps(c.checkout()[1], indent=2, sort_keys=True), 'scripts': str(self.plugin_dir / 'scripts')}
        if role in ('implementor', 'reviewer', 'fixer') and not provider_run:
            inputs['open_cards'] = self._open_cards(c)
        if provider_run:
            # implementor-run.sh builds its own prompt; the model is passed only when it is not implementor.model
            run.stage_args = [c.n, c.worktree(), c.branch()] + ([dispatch.model] if dispatch.escalated else [])
            run.round = note.get('round') if isinstance(note.get('round'), int) else 0
        elif role == 'implementor':
            inputs.update(worktree=c.worktree(), branch=c.branch(), project_rules=rules)
            if name == 'continue_implementor':
                inputs['note'] = note
            run.round = note.get('round') if isinstance(note.get('round'), int) else 0
        elif role == 'fixer':
            findings = conflict or self._labelled(c.row.get('findings')) or self._severe(review_for(note, None, c.row.get('state')).get('findings'))
            if not findings:
                raise _Fail('no Critical/Important findings to fix')
            inputs.update(pr=c.pr(note.get('pr')), worktree=c.worktree(), findings=self._lines(findings))
            run.round = note.get('round') if isinstance(note.get('round'), int) else 0
        else:
            self._review_inputs(c, run, note, card, inputs)
        if not run.script:
            inputs['epic'] = epic
            run.prompt = run.base_prompt = role_prompt(role, inputs, c.tmp)
        elif epic is not None:
            # a provider script builds its own prompt: it is given the section's text as a file
            run.stage_args = ['--epic-file', c._file(epic)] + run.stage_args
        run.attempts_before = c.attempts_before if role == 'implementor' else None
        run.guard = self._role_snapshot(card)
        self._launch(run)
        return 'session'

    def _epic_text(self, c, card, log=False):
        """The `Epic` section of a child card's prompt, read once per dispatch: `E<id>: <title>`, the intent and
        the design at its revision, and with `log` the as-built log. None for a card with no epic, and for one whose
        epic cannot be read (one event; the action goes on without it)."""
        epic = card.get('epic')
        if not _posint(epic):
            return None
        got = c.soft('epic.sh', 'read', epic)
        view = _json(got.stdout) if not got.timed_out and got.rc == 0 else None
        rev = view.get('design_rev') if isinstance(view, dict) else None
        if not (isinstance(rev, int) and not isinstance(rev, bool) and rev >= 0):
            self.state.event('epic', card=c.n, message='E%d could not be read for C%d' % (epic, c.n))
            return None
        text = 'E%d: %s\n\n### Intent\n%s\n\n### Design (revision %d)\n%s' % (
            epic, _first_line(str(view.get('title') or '')), str(view.get('intent') or '').strip('\n') or 'none',
            rev, str(view.get('design') or '').strip('\n') or 'none')
        lines = self._sample_lines(c, card, epic, view)
        if lines:
            text += '\n\n### Samples\n' + '\n'.join(lines)
        if log:
            text += '\n\n### As-built log\n' + self._epic_log_text(view.get('log'))
        return text

    _SAMPLE_FILES = {'html': 'index.html', 'svg': 'image.svg'}

    def _sample_lines(self, c, card, epic, view):
        """One `- <title>: <absolute path>` line for each sample the card names. A sample the epic no longer lists,
        or whose file is gone, is left out with one event."""
        wanted = card.get('samples')
        if not isinstance(wanted, list):
            return []
        listed = {s.get('sid'): s for s in view.get('samples') or [] if isinstance(s, dict)}
        board_dir = (c.config.get('board') or {}).get('dir') or _markers.DEFAULT_DIR
        lines = []
        for sid in wanted:
            if not isinstance(sid, str):
                continue
            sample = listed.get(sid)
            name = self._SAMPLE_FILES.get(sample.get('kind')) if sample else None
            path = os.path.abspath(str(self.root / board_dir / 'epics' / str(epic) / 'samples' / sid / name)) if name else None
            if not path or not os.path.isfile(path):
                self.state.event('epic', card=c.n, message='sample %s of E%d no longer exists for C%d' % (sid, epic, c.n))
                continue
            title = _first_line(str(sample.get('title') or '')) or sid
            lines.append('- %s: %s' % (title, path))
        return lines

    def _role_attention(self, c, role, reason):
        """Hold the card for a person: note.role_guard stops the planner until it is cleared."""
        c.merge(dict(_RESET, role_guard={'role': role, 'status': 'attention', 'reason': reason}))
        self.state.set_attention(c.n, reason)
        self.state.event('attention', card=c.n, role=role, reason=reason)

    @staticmethod
    def _no_next_model(c, provider):
        config = c.checkout()[1]
        model = (config.get('implementor') or {}).get('model')
        return _Attention(_first_line(
            'the implementor is due to escalate, but %s has no next model in providers.%s.models: add a stronger '
            'model after it there (or raise models.escalate_after_rounds), then clear this attention'
            % (model, provider)))

    def _implementor_rules(self, c):
        """The project rules for an implementor session, or None: the implementor.persona file text, then the
        implementor.persona_append text, from the card's own repo. A set path that cannot be read is attention,
        never a fallback."""
        root, config = c.checkout()
        section = config.get('implementor') if isinstance(config.get('implementor'), dict) else {}
        parts = []
        configured = section.get('persona')
        if configured is not None:
            shown = _first_line(str(configured))
            if (not isinstance(configured, str) or not configured or configured.startswith('/')
                    or '..' in configured.split('/') or not (Path(root) / configured).is_file()):
                raise _Attention('implementor.persona not found: %s' % shown)
            try:
                parts.append((Path(root) / configured).read_text(errors='replace').strip('\n'))
            except OSError as exc:
                raise _Attention('implementor.persona unreadable: %s: %s' % (shown, _first_line(str(exc))))
        append = section.get('persona_append')
        if isinstance(append, str) and append.strip():
            parts.append(append.strip('\n'))
        return '\n\n'.join(parts) + '\n' if parts else None

    def _open_cards(self, c, with_state=False, closed=False):
        """One `#<n> <title>` line per card that is not done or wont_do, the card itself left out; `none` when
        there are none or the board cannot be listed. With `with_state` each line is `#<n> <state> <title>`, and
        ` PR <url>` follows it for a card that has one. With `closed`, the done and wont_do cards are listed too."""
        # a read-only listing for the prompt, not a step of the card's action: it goes straight to the script
        result = scripts.run(c.d.root, 'board-list.sh', '--all', timeout=60, env=c.d.env)
        if result.timed_out or result.rc != 0:
            return 'none'
        # one array per state, in board order; done and wont_do are always the last two, whatever the stages
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        if len(lines) < 2:
            return 'none'
        out = []
        for line in (lines if closed else lines[:-2]):
            try:
                items = json.loads(line)
            except ValueError:
                return 'none'
            for item in items if isinstance(items, list) else ():
                if (isinstance(item, dict) and type(item.get('number')) is int and item['number'] != c.n
                        and isinstance(item.get('title'), str)):
                    title = ' '.join(item['title'].split())
                    if with_state:
                        state_name = item.get('state') if isinstance(item.get('state'), str) else 'unknown'
                        title = '%s %s' % (state_name, title)
                        if isinstance(item.get('pr_url'), str) and item['pr_url']:
                            title += ' PR ' + item['pr_url']
                    out.append((item['number'], title))
        return '\n'.join('#%d %s' % item for item in sorted(out)) or 'none'

    @staticmethod
    def _stage_name(stage):
        name = stage.get('name')
        if not isinstance(name, str) or not _STAGE.fullmatch(name):
            raise _Invalid('stage', name)
        return name

    def _review_inputs(self, c, run, note, card, inputs):
        name, d, stage = c.row['action'], run.dispatch, run.stage
        pr = c.pr(note.get('pr'))
        run.round = 1 if name == 'start_review' else note.get('round') if _posint(note.get('round')) else 1
        # The reviewer's own previous record; a stage reviewing in parallel for the first time has none, and
        # compares against last_review as before
        last = review_for(note, stage, c.row.get('state')) or (
            note.get('last_review') if isinstance(note.get('last_review'), dict) else {})
        previous = last.get('sha') if isinstance(last.get('sha'), str) and _SHA.fullmatch(last['sha']) else None
        findings = self._severe(last.get('findings')) if run.round >= 2 else []
        report = self._latest_report(card, built=bool(stage))
        stale = bool(report) and self._report_predates_head(c, pr, card, built=bool(stage))
        accepted = accepted_sha(note)
        if (d.runner in _SCRIPT_RUNNERS and stage and previous is None and run.round < 2
                and name == 'review_stage'):
            # A stage's first review, before the evidence review has reported: start where the evidence
            # reviewer's round 1 starts, the merge-base worktree.sh review prints for the stage's checkout
            previous = self._review_base(c, run, pr, note, stage)
        if d.runner in _SCRIPT_RUNNERS:
            return self._script_args(c, run, pr, previous, findings, None if stale else report, accepted)
        # A stage reviewer gets its own checkout, so reviewers of one card running together never share one
        extra = (stage,) if name == 'review_stage' and stage else ()
        if extra and _posint(c.row.get('pass')) and c.row['pass'] > 1:
            extra += ('--pass', str(c.row['pass']))   # pass i > 1 has its own checkout; pass 1 keeps the stage's
        # A stacked card is reviewed against its parent branch: worktree.sh prints the merge-base with it
        stack = note.get('stack')
        if isinstance(stack, dict):
            sbase = stack.get('base')
            if not isinstance(sbase, str) or not _BRANCH.fullmatch(sbase):
                raise _Invalid('stack', stack)
            extra += (sbase,)
        data = _json(c.step('worktree.sh', 'review', c.n, pr, *extra).stdout)
        if not (isinstance(data, dict) and isinstance(data.get('path'), str) and os.path.isabs(data['path'])
                and isinstance(data.get('sha'), str) and _SHA.fullmatch(data['sha'])):
            raise _Fail('worktree.sh review printed an unexpected result')
        run.sha = data['sha']
        if accepted and not (run.round >= 2 or stage):
            # An accepted head counts only while it is still in the PR's history (a new PR or a
            # rewritten branch leaves it behind); otherwise round 1 compares against the merge-base.
            if self.git(data['path'], 'merge-base', '--is-ancestor', accepted, 'HEAD').rc != 0:
                accepted = None
        prev_sha = previous if (run.round >= 2 or stage) else (accepted or data.get('base'))
        if stage and previous is None and run.round < 2:
            prev_sha = data.get('base')
        if not (isinstance(prev_sha, str) and _SHA.fullmatch(prev_sha)):
            raise _Fail('no previous review sha for round %d' % run.round)
        diff = self.gh(self.root, 'pr', 'diff', str(pr), '--repo', c.repo())
        if diff.timed_out or diff.rc != 0:
            raise _Fail(_first_line(diff.stderr) or 'gh pr diff failed')
        if stale:
            report = ('none: the latest report predates the PR head, so there is no claim to re-check. '
                      'Write `## Claim check` as exactly `%s`.' % _PREDATES_LINE)
        inputs.update(pr=pr, diff=diff.stdout, report=report, worktree=data['path'], round=run.round,
                      prev_sha=prev_sha, findings=self._lines(findings))
        if stage:
            inputs.update(stage_name=stage, brief=c.row['stage'].get('brief'),
                          post='Check and post your report in one Bash call: `bash %s/parse-report.sh --role '
                               'stage-reviewer <path> && bash %s/board-comment.sh %d <path>`'
                               % (inputs['scripts'], inputs['scripts'], c.n))

    def _review_base(self, c, run, pr, note, stage):
        """The merge-base worktree.sh review prints for a stage's checkout (None when it prints none)."""
        extra = (stage,)
        if _posint(c.row.get('pass')) and c.row['pass'] > 1:
            extra += ('--pass', str(c.row['pass']))
        stack = note.get('stack')
        if isinstance(stack, dict):
            sbase = stack.get('base')
            if not isinstance(sbase, str) or not _BRANCH.fullmatch(sbase):
                raise _Invalid('stack', stack)
            extra += (sbase,)
        data = _json(c.step('worktree.sh', 'review', c.n, pr, *extra).stdout)
        base = data.get('base') if isinstance(data, dict) else None
        return base if isinstance(base, str) and _SHA.fullmatch(base) else None

    def _script_args(self, c, run, pr, previous, findings, report, accepted=None):
        """argv tail for evidence-review.sh / stage-review.sh (the provider scripts post their own report)."""
        stage, args = run.stage, [c.n, pr]
        if stage:
            head = self.gh(self.root, 'pr', 'view', str(pr), '--repo', c.repo(), '--json', 'headRefOid', '--jq',
                           '.headRefOid')
            run.sha = head.stdout.strip()
            if head.timed_out or head.rc != 0 or not _SHA.fullmatch(run.sha):
                raise _Fail(_first_line(head.stderr) or 'could not read the PR head')
            if previous is None:
                raise _Fail('no previous review sha for stage %s' % stage)
            args += ['--stage', stage, '--round', run.round, '--prev-sha', previous]
            if run.round >= 2:
                args += ['--findings', c._file(findings)]
            if report is not None:
                args += ['--impl-report', c._file(report)]
        else:
            args += ['--round', run.round]
            if report is not None:
                args += ['--impl-report', c._file(report)]
            if run.round >= 2:
                if previous is None:
                    raise _Fail('no previous review sha for round %d' % run.round)
                args += ['--prev-sha', previous, '--findings', c._file(findings)]
            elif accepted:
                args += ['--prev-sha', accepted]
        run.stage_args = args

    def _launch(self, run):
        c, d = run.c, run.dispatch
        if run.prior:
            run.action.work_column = run.prior   # the column the card is in while the role works
        sup = c.config.get('supervisor') or {}
        env = dict(os.environ)
        env.update(self.env)
        if sup.get('allow_api_key') is not True:
            env.pop('ANTHROPIC_API_KEY', None)   # the fleet bills the person's login, not a stray key
        env.setdefault('FLEET_BOARD_RUN_ID', str(self.state.run_id))
        card_repo = c.row.get('repo')
        home_repo = (self.config_loader().get('board') or {}).get('repo')
        if card_repo and str(card_repo).lower() != str(home_repo or '').lower():
            env['FLEET_BOARD_HOME'] = str(self.root)   # a card of another repo: its board is the home board
        root, attempt_timeout = self.root, sup.get('attempt_timeout_seconds')
        if run.provider_implementor:
            # the runner reads the config of the directory it runs in, and ends a slow provider itself (a
            # provider failure, with the post-run check): it is killed only well after that
            root, card_config = c.checkout()
            own = (card_config.get('implementor') or {}).get('timeout') \
                or (card_config.get('supervisor') or {}).get('attempt_timeout_seconds') or 7200
            if _posint(own):
                attempt_timeout = own + _RUNNER_MARGIN
        argv = self.roles.command(d, run.prompt, c.config, self.plugin_dir, stage_args=run.stage_args)
        mode = None if run.script else ((c.config.get('headless') or {}).get('permission_mode') or 'auto')
        label = 'card-%d-%s-%d-%d' % (c.n, c.row['action'], int(self.clock() * 1000), run.attempt)
        kill_grace = sup.get('shutdown_grace_seconds', getattr(self.roles, 'DEFAULT_KILL_GRACE', 5.0))
        if run.provider_implementor:
            kill_grace = max(kill_grace, _STOP_CHECK_GRACE)
        try:
            run.action.session = self.roles.launch(
                argv, root=root, log_dir=self.log_dir, label=label, env=env,
                attempt_timeout=attempt_timeout,
                progress_timeout=None if run.script else sup.get('progress_timeout_seconds'),
                permission_mode=mode,
                kill_grace=kill_grace,
                stage=run.script)
        except BaseException:
            self._give_back_attempt(run)   # no session ever existed: the card was not tried
            raise
        if run.provider_implementor:
            _allow_stop_check(run.action.session)
        self._runs[id(run.action)] = run   # a card's reviewers run together, so a run is keyed by its action
        self._own_marker(c, run.action, getattr(run.action.session, 'pid', None))

    def _own_marker(self, c, action, pgid):
        """Write the card's active marker naming the session's process group (State.end removes it)."""
        if type(pgid) is not int or pgid <= 1:
            return
        previous = (action.marker, action.pgid)
        try:
            action.marker = _markers.write(self.root, (c.config.get('board') or {}).get('dir'), c.n, pgid)
            action.pgid = pgid
        except OSError as exc:
            c.warn('active marker not written: %s' % exc)
            _markers.clear(*previous)

    def _give_back_attempt(self, run):
        """Undo the implementor attempt charged before dispatch (a provider failure is not the card's)."""
        if run.attempts_before is None:
            return
        try:
            run.c.merge({'implementor_attempts': run.attempts_before})
        except _Fail as exc:
            run.c.warn('could not give back the implementor attempt: ' + str(exc))

    # report reconciliation (manager.md section 3) -----------------------------------------------------------
    def finish(self, action, result, allow_redispatch=True):
        """Check a finished role's report and apply it. Returns an Outcome; `redispatch=True` means the report
        was rejected and `action.session` is a new session (the action stays active)."""
        run = self._runs.get(id(action))
        if run is None or run.action is not action:
            raise ValueError('no role session for card %r' % (action.card,))
        c = run.c
        ledger_line = self._record_usage(run, result)
        try:
            outcome = self._reconcile(run, result, allow_redispatch)
        except _Fail as exc:
            self._failed(c, action.action, str(exc))
            outcome = Outcome(c.n, False, False, None)
        except BaseException:
            self._release(run)
            raise
        if ledger_line is not None:
            c.comment_soft(duration_comment(ledger_line))
        if not outcome.redispatch:
            self._release(run)
            if c.reached_done:
                self._cleanup_done()
        return outcome

    def _release(self, run):
        self._runs.pop(id(run.action), None)
        if run.role in ('checker', 'architect') and getattr(run, 'checkout', None):
            self._remove_checkout(run.c, run.checkout)
        if getattr(run, 'design_out', None):
            self._drop_design_out(run.design_out)
        if run.action in self.state.actions_for(run.c.n):
            self.state.end(run.c.n, run.action)
        shutil.rmtree(run.c.tmp, ignore_errors=True)

    def _record_usage(self, run, result):
        """Append one ledger line for the finished session and add its counts to the run's totals. Unreadable
        usage is recorded as unknown (null), never zero. A failed write is a warning: the card's work stands.
        The ledger action is the candidate name, except a review stage's, which is `review_<stage name>` (spec
        section 8). A rejected report that is re-dispatched ends one session and starts another: each session writes
        its own line, and the redispatched one reuses the action's `started_at`."""
        action = run.action
        u = result.usage
        counts = {'input': getattr(u, 'input', None), 'output': getattr(u, 'output', None),
                  'cache_write': getattr(u, 'cache_write', None), 'cache_read': getattr(u, 'cache_read', None)}
        line = {'run_id': self.state.run_id, 'card': action.card, 'kind': 'card', 'column': ledger_column(action),
                'action': ('review_' + run.stage) if run.stage else action.action, 'role': action.role,
                'provider': action.provider,
                # a failed provider implementor prints no model: the one it was started on is the one it ran
                'model': getattr(u, 'model', None) or (run.dispatch.model if run.provider_implementor else None),
                'started_at': _iso(action.started_at),
                'ended_at': _iso(self.clock()), 'log': result.log_path, **counts}
        self.state.add_tokens(counts, action.card)
        try:
            (self.ledger or _usage.append)(self.root, line, ((run.c.config.get('board') or {}).get('dir')
                                                             or _usage.DEFAULT_DIR))
        except (OSError, ValueError) as exc:
            self.state.event('warning', card=action.card, message='usage not recorded: %s' % exc)
            return None
        return line

    def _reconcile(self, run, result, allow):
        c = run.c
        tripped = self._guard_tripped(run)
        if tripped is not None:
            return tripped
        if run.provider_implementor and result.exit_code == 3:
            # the guard or the runner already commented on the card. This holds for a stopped run too
            # (cancelled or timed out): the post-run check runs before the runner ends.
            data = _json(result.report_text)
            reason = data.get('attention') if isinstance(data, dict) else None
            reason = reason or next(iter(self._error_lines(result)[-1:]), None) or 'the provider run raised an attention'
            self._role_attention(c, run.role, _first_line(str(reason)))
            return Outcome(c.n, False, False, None)
        if result.cancelled:
            return Outcome(c.n, False, False, None)
        if result.failure == 'provider':
            self.state.event('provider_failure', card=c.n, provider=run.dispatch.provider, reason=result.reason)
            self._give_back_attempt(run)
            return Outcome(c.n, False, False, run.dispatch.provider)
        if run.role == 'checker' and self._card_digest(self._read_card(c)) != run.digest:
            # the owner changed the card while the check ran: its verdict describes a card that is gone
            self.state.event('premise', card=c.n, message='premise verdict dropped: card changed')
            return Outcome(c.n, False, False, None)
        if run.script:
            return self._reconcile_script(run, result)
        if result.failure:
            raise _Fail(result.reason or 'the role failed')
        return self._check(run, self._file_report(c, result.report_text or ''), allow)

    @staticmethod
    def _file_report(c, text):
        return c._file(text)

    def _error_lines(self, result):
        try:
            text = Path(result.log_path).with_suffix('.err').read_text(errors='replace')
        except OSError:
            return []
        return [_first_line(line) for line in text.splitlines() if line.strip()][-20:]

    def _reconcile_script(self, run, result):
        c, code = run.c, result.exit_code
        lines = self._error_lines(result)
        last = lines[-1] if lines else ''
        if result.failure:
            if result.timed_out or code not in (2, 6, 7):
                raise _Fail(last or result.reason or 'exit %s' % code)
            if code == 2:
                return self._driver_bug(run, last)
            if code == 6:
                return self._rejected_twice(run, lines, last or 'report rejected twice')
            return self._block_stage(run, last)
        data = _json(result.report_text)
        report = data.get('report_file') if isinstance(data, dict) else None
        if not isinstance(report, str) or not report:
            raise _Fail('%s printed no report_file' % run.dispatch.runner)
        return self._check(run, report, False, script=data)

    def _driver_bug(self, run, message):
        self.state.event('action_failed', card=run.c.n, action=run.c.row['action'], error='driver bug: ' + message)
        self.state.pause('driver bug: ' + message)
        return Outcome(run.c.n, False, False, None)

    def _rejected_twice(self, run, lines, message):
        c = run.c
        if run.role == 'architect':
            self.state.event('action_failed', card=c.n, action=c.row['action'], error=message)
            self._record_failed(c, message)
            return Outcome(c.n, False, False, None)
        if run.role == 'checker' and run.mode == 'check':
            message = self._check_failure(message)
            self.state.count_premise('failed')
        entry = {'role': run.role, 'round': run.round if run.round is not None else 0,
                 'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(self.clock())), 'errors': lines[:20]}
        self.state.event('action_failed', card=c.n, action=c.row['action'], error=message)
        patch = c.failure_patch(message)
        c.merge(dict(patch, report_errors=[entry]))
        if run.role == 'checker' and run.mode == 'draft':
            self._draft_gave_up(c, patch.get('action_failures'))
        return Outcome(c.n, False, False, None)

    def _commits_since_review(self, run):
        """`--commits-since-review <n>` for a fixer report (a not_reproducible fixer must have committed nothing)."""
        if run.role != 'fixer' or run.conflict:
            return []
        sha = (run.c.note().get('last_review') or {}).get('sha')
        if not (isinstance(sha, str) and _SHA.fullmatch(sha)):
            return []
        files = [g for g in ((run.c.config.get('supervisor') or {}).get('version_files') or []) if isinstance(g, str)]
        count = commits_since_review(self.git, run.c.worktree(), sha, files)
        return ['--commits-since-review', count] if count is not None else []

    def _check(self, run, report, allow, script=None):
        c = run.c
        flags = self._commits_since_review(run) if script is None else []
        if run.role in ('merger', 'checker', 'architect'):
            flags = ['--mode', run.mode]
        result = c.soft('parse-report.sh', '--role', run.role, *(flags + [report]))
        if result.timed_out:
            raise _Fail('parse-report.sh timed out')
        lines = [line for line in result.stderr.splitlines() if line.strip()]
        if result.rc == 2:
            return self._driver_bug(run, _first_line(result.stderr))
        if result.rc == 1:
            first = lines[0] if lines else 'parse-report rejected the report'
            if script is not None:
                return self._rejected_twice(run, lines, first)
            if run.attempt == 2:
                return self._rejected_twice(run, lines, '%s report rejected twice: %s' % (run.role, first))
            if not allow:
                raise _Fail('%s report rejected: %s' % (run.role, first))
            run.prompt = run.base_prompt + '\n' + rejection_text(lines) + '\n'
            run.attempt = 2
            self._launch(run)
            return Outcome(c.n, False, True, None)
        parsed = _json(result.stdout) if result.rc == 0 else None
        if not isinstance(parsed, dict):
            raise _Fail('parse-report.sh exited %d' % result.rc if result.rc else 'parse-report.sh printed no JSON')
        run.report_file = report
        self._apply(run, parsed, script)
        return Outcome(c.n, True, False, None)

    def _review_record(self, run, parsed, script):
        counts = parsed.get('counts') or {}
        d, stage = run.dispatch, run.stage
        if script is not None:
            sha, provider, model, agent = run.sha if stage else script.get('sha'), script.get('provider'), \
                script.get('model'), None
        elif stage:
            sha, provider, model, agent = run.sha, None, d.model, d.agent
        else:
            sha, provider, model, agent = run.sha, None, None, None
        return {'round': run.round, 'sha': sha, 'critical': counts.get('critical', 0),
                'important': counts.get('important', 0), 'findings': parsed.get('findings') or [],
                'stage': stage, 'agent': agent, 'model': model, 'provider': provider}

    def _apply(self, run, parsed, script):
        """Section 3.6 in order: last_verified, last_review, pr, blocked handling, follow-ups; then the action's
        own effect (round + 1, the conflict reset, last_fix) folded into the last merge with the counter reset."""
        c, role, status = run.c, run.role, parsed.get('status')
        if role == 'merger':
            return self._apply_merger(run, parsed)
        if role == 'checker':
            return (self._settle_draft if run.mode == 'draft' else self._settle_premise)(c, run, parsed)
        if role == 'architect':
            return self._settle_epic(c, run, parsed)
        note = c.note()
        patch = {'last_verified': (parsed.get('verified') or {}).get('line')}
        final = dict(_RESET)
        if role in ('reviewer', 'stage-reviewer'):
            patch['last_review'] = self._review_record(run, parsed, script)
            # Each reviewer keeps its own latest report ("evidence" or the stage name): parallel reviewers at one
            # head never replace each other, so the planner does not replan one that already reported
            reviews = dict(note.get('reviews')) if isinstance(note.get('reviews'), dict) else {}
            reviews[run.stage or 'evidence'] = patch['last_review']
            patch['reviews'] = reviews
            # A stage report for pass i of required_passes is also kept in review_passes[stage], the pass records at
            # the reviewed head: a record at another head, or an earlier record of the same pass, is dropped
            number = c.row.get('pass')
            if run.stage and _posint(number) and re.fullmatch(r'[0-9a-f]{40}', str(patch['last_review'].get('sha'))):
                record = {'pass': number}
                record.update({k: patch['last_review'][k] for k in ('round', 'sha', 'critical', 'important', 'findings')})
                passes = dict(note.get('review_passes')) if isinstance(note.get('review_passes'), dict) else {}
                kept = [r for r in (passes.get(run.stage) or []) if isinstance(r, dict)
                        and r.get('sha') == record['sha'] and r.get('pass') != number]
                passes[run.stage] = sorted(kept + [record], key=lambda r: r['pass'])
                patch['review_passes'] = passes
                patch['reviews'][run.stage] = dict(patch['last_review'], **{'pass': number})
                patch['last_review'] = patch['reviews'][run.stage]
            # finding_rounds: per reviewer, the rounds in which it reported Critical or Important findings. One
            # more per card round (last_round keeps a repeat report of the same round from counting twice, as a
            # required_passes pass does), never fewer; a clean report and an advisory stage leave it alone
            stage_row = c.row.get('stage') if isinstance(c.row.get('stage'), dict) else {}
            record = patch['last_review']
            if (record['critical'] or record['important']) and stage_row.get('advisory') is not True \
                    and isinstance(run.round, int):
                counts = dict(note.get('finding_rounds')) if isinstance(note.get('finding_rounds'), dict) else {}
                mine = counts.get(run.stage or 'evidence')
                mine = mine if isinstance(mine, dict) else {}
                if not (isinstance(mine.get('last_round'), int) and mine['last_round'] >= run.round):
                    counts[run.stage or 'evidence'] = {'count': (mine.get('count') if isinstance(mine.get('count'), int)
                                                                 else 0) + 1, 'last_round': run.round}
                    patch['finding_rounds'] = counts
            laps = self._review_laps(note, run, c.row, patch['last_review'].get('sha'))
            if laps is not None:
                patch['review_laps'] = laps
            # A card a person moved out of Blocked still has state blocked in its note; this review is the one
            # the planner asked for, so record the column the card is in, or the planner plans it again
            if note.get('state') == 'blocked' and status != 'blocked' and run.prior in c.states() \
                    and run.prior != 'blocked':
                patch['state'] = run.prior
            if not run.stage and isinstance(c.row.get('models'), dict):
                final['models'] = c.row['models']
        if role == 'implementor' and _posint(parsed.get('pr')):
            patch['pr'] = parsed['pr']
        c.merge(patch)
        if role == 'implementor' and status != 'blocked' and _posint(parsed.get('pr')):
            # The session ended normally with a PR: the card leaves In Progress now, since a stop means no later
            # cycle plans start_review.
            c.step('review-stages.sh', 'route', c.n, parsed['pr'])
            c.move('in_review')
            c.merge({'state': 'in_review', 'round': 1})
        if status == 'blocked':
            self._blocked(run, parsed, final)
        self._followups(run, parsed, note)
        if role == 'fixer':
            final['review_laps'] = None   # a fixer ran: the reviewers' next reports start a fresh lap count
        if status == 'done' and role == 'fixer':
            if run.conflict:
                self._conflict_done(run, final)
            else:
                final.update(round=(note.get('round') if isinstance(note.get('round'), int) else 0) + 1,
                             **c.models_patch(strict=False))
                if c.row.get('escalated'):
                    final.update(escalated=True, escalated_at_round=final['round'])
        elif status == 'not_reproducible':
            final['last_fix'] = {'status': 'not_reproducible', 'round': run.round}
        (c.merge if role == 'fixer' else c.merge_soft)(final)

    @staticmethod
    def _review_laps(note, run, row, sha):
        """The note's review_laps after this reviewer's report: {sha, checks, count, seen}. A lap ends when a
        reviewer reports again at a head it already reported at in this lap (with the same red checks): the count
        rises and `seen` starts over with it. A new head or other red checks start at 1; a fixer clears it. None
        (leave it as it is) when the record's head is not a full sha."""
        if not (isinstance(sha, str) and re.fullmatch(r'[0-9a-f]{40}', sha)):
            return None
        checks = sorted({chk['name'] for chk in (row.get('red_checks') or [])
                         if isinstance(chk, dict) and isinstance(chk.get('name'), str)})
        key = run.stage or 'evidence'
        if run.stage and _posint(row.get('pass')):
            key = '%s#%d' % (run.stage, row['pass'])
        old = note.get('review_laps') if isinstance(note.get('review_laps'), dict) else {}
        seen = [k for k in (old.get('seen') or []) if isinstance(k, str)]
        count = old.get('count') if _posint(old.get('count')) else 0
        if old.get('sha') != sha or sorted(old.get('checks') or []) != checks or not count:
            return {'sha': sha, 'checks': checks, 'count': 1, 'seen': [key]}
        if key in seen:
            return {'sha': sha, 'checks': checks, 'count': count + 1, 'seen': [key]}
        return {'sha': sha, 'checks': checks, 'count': count, 'seen': seen + [key]}

    def _settle_premise(self, c, run, parsed):
        """Act on a checker's verdict. Its follow-up lines (Out of scope, Bugs found) are ignored: a check files
        nothing. `go` and `needs` settle on their own; `built` and `stale` reach the owner as one proposal to decide
        (only a person approves or confirms it, with premise-settle.sh)."""
        status = parsed.get('status')
        try:
            c.comment(Path(run.report_file).read_text())
        except (OSError, _Fail) as exc:
            c.warn('checker report not posted: %s' % exc)
        if status in ('needs', 'built', 'stale'):
            self.state.count_premise('checked')
            self.state.count_premise(status)
            if status == 'needs':
                return self._premise_needs(c, parsed)
            if status == 'built':
                return self._premise_built(c, run, parsed)
            return self._premise_stale(c, run, parsed)
        if status != 'go':
            raise _Fail('verdict %s is not handled' % status)
        c.step('premise.sh', 'stamp', c.n, '--by', 'check', '--sha', run.head)
        c.merge(dict(_RESET, premise_check={'head': run.head, 'verdict': status, 'at': _iso(self.clock())}))
        self.state.count_premise('checked')
        self.state.count_premise('go')
        self._premise_event(c, 'go', 'stamped')

    def _premise_event(self, c, verdict, did):
        """One event for a settled verdict: what the check found and what the supervisor did with it."""
        self.state.event('premise', card=c.n, message='premise #%d: %s -> %s' % (c.n, verdict, did))

    def _settle_draft(self, c, run, parsed):
        """Act on a drafting verdict. `duplicate` and `fixed` close the follow-up (Won't do, with the reason);
        `drafted` writes the card's Why, Scope and acceptance and stamps it, and a bug whose repro failed on the
        default branch goes to Ready while this run's cap allows; otherwise it stays in Backlog, with the first
        reason it did not. The report itself is not posted."""
        status = parsed.get('status')
        if status == 'duplicate':
            m = parsed.get('card')
            if not _posint(m) or m == c.n:
                raise _Fail('the duplicate verdict names #%s, which is not another card' % m)
            if self._premise_card(c, m) is None:
                raise _Fail('the duplicate verdict names #%d, which does not exist' % m)
            c.move('wont_do')
            c.comment_soft('Follow-up draft: duplicate of #%d.' % m)
            self._premise_event(c, 'duplicate', 'closed as duplicate of #%d' % m)
            return c.merge_soft(dict(_RESET))
        if status == 'fixed':
            evidence = ['- `%s` :: %s' % (e.get('command', ''), e.get('output', ''))
                        for e in parsed.get('evidence') or [] if isinstance(e, dict)]
            c.move('wont_do')
            c.comment_soft('\n\n'.join(['Follow-up draft: already fixed on the default branch.'] + ['\n'.join(evidence)]))
            self._premise_event(c, 'fixed', 'closed as already fixed')
            return c.merge_soft(dict(_RESET))
        if status != 'drafted':
            raise _Fail('verdict %s is not handled' % status)
        card = self._premise_card(c, c.n) or {}
        record = card.get('followup') if isinstance(card.get('followup'), dict) else {}
        proposal = parsed.get('proposal') if isinstance(parsed.get('proposal'), dict) else {}
        draft = {'why': parsed.get('why') or '', 'scope': proposal.get('scope') or '',
                 'acceptance': proposal.get('acceptance') or []}
        c.step('premise.sh', 'apply-draft', c.n, c._file(draft))
        lint = c.soft('card-lint.sh', c.n)
        if lint.timed_out or lint.rc not in (0, 1):
            raise _Fail('card-lint.sh ' + ('timed out' if lint.timed_out else _first_line(lint.stderr) or 'exited %d' % lint.rc))
        rules = []
        for line in lint.stdout.splitlines():
            rule = line.split(':')[0].strip()
            if rule and rule not in rules:
                rules.append(rule)
        c.step('premise.sh', 'stamp', c.n, '--by', 'check', '--sha', run.head)
        settings = c.config.get('followups') if isinstance(c.config.get('followups'), dict) else {}
        cap = settings.get('auto_ready_cap')
        cap = cap if isinstance(cap, int) and not isinstance(cap, bool) and cap >= 0 else 5
        repro = parsed.get('repro') if isinstance(parsed.get('repro'), dict) else None
        reason = None
        if record.get('kind') != 'bug':
            reason = 'not a bug report'
        elif repro is None:
            reason = 'no repro was run'
        elif repro.get('result') != 'failed':
            reason = 'the repro did not fail on the default branch'
        elif lint.rc != 0:
            reason = 'card lint failed: %s' % ', '.join(rules)
        elif settings.get('auto_ready', 'bugs') != 'bugs':
            reason = 'followups.auto_ready is none'
        elif not self.state.take_auto_ready(cap):
            reason = "this run's cap of %d is used" % cap
        if reason is None:
            c.move('ready')
        else:
            c.comment('Drafted; left in Backlog: %s.' % reason)
        self.state.count_premise('drafted')
        self._premise_event(c, 'drafted', 'drafted, in Backlog' if reason else 'drafted, to Ready')
        c.merge_soft(dict(_RESET))

    def _premise_card(self, c, number):
        """Another card as board-read.sh prints it, or None when the board does not hold it."""
        result = c.soft('board-read.sh', number)
        if result.timed_out:
            raise _Fail('board-read.sh timed out')
        if result.rc != 0:
            if 'not found' in (result.stderr or ''):
                return None
            raise _Fail(_first_line(result.stderr) or 'board-read.sh exited %d' % result.rc)
        card = _json(result.stdout)
        if not isinstance(card, dict):
            raise _Fail('board-read.sh printed no card')
        return card

    def _premise_needs(self, c, parsed):
        """A needs verdict: add the named card as a dependency when it is on its way to being built, else ask."""
        m = parsed.get('card')
        if not _posint(m):
            raise _Fail('the needs verdict names no card')
        if m == c.n:
            return self._premise_question(c, 'needs #%d, which is the card itself' % m, verdict='needs')
        other = self._premise_card(c, m)
        if other is None:
            return self._premise_question(c, 'needs #%d, which does not exist' % m, verdict='needs')
        state = other.get('state')
        in_flight = state in ('ready', 'in_progress', 'in_review', 'merging', 'human_qa') \
            or (isinstance(state, str) and state.startswith('review_'))
        if not in_flight:
            return self._premise_question(c, 'needs #%d, which is %s' % (m, state), verdict='needs')
        own = self._premise_card(c, c.n) or {}
        if m in (own.get('blocked_by') or []):
            return self._premise_question(c, 'needs #%d, which is already a dependency of this card' % m, verdict='needs')
        seen, todo = set(), [m]
        while todo:
            number = todo.pop()
            if number in seen:
                continue
            seen.add(number)
            card = other if number == m else self._premise_card(c, number)
            for dep in (card or {}).get('blocked_by') or []:
                if dep == c.n:
                    return self._premise_question(c, 'needs #%d, which depends on this card' % m, verdict='needs')
                todo.append(dep)
        c.step('premise.sh', 'add-dep', c.n, m)
        c.comment('Premise check: needs #%d, which is %s. Added as a dependency.' % (m, state))
        c.merge(dict(_RESET))
        self._premise_event(c, 'needs', 'depends on #%d' % m)

    def _premise_question(self, c, text, proposal=None, title=_PREMISE_UNSETTLED, verdict=None):
        """Block the card for a person: the check could not settle it, or found a proposal for them to decide.
        The proposal is stored first, so a card is never Blocked with a question and no proposal to answer."""
        if proposal is not None:
            c.step('premise-settle.sh', 'propose', c.n, c._file(proposal))
        c.move('blocked')
        c.merge(dict(_RESET, state='blocked', blocked_from='ready'))
        c.comment('%s\n\n%s' % (title, text))
        if verdict:
            self._premise_event(c, verdict, 'asked: ' + {_PREMISE_CLOSE: 'close as already built',
                                                         _PREMISE_REWRITE: 'approve rewrite'}.get(title, 'could not settle'))

    @staticmethod
    def _scope_section(body):
        """The text of a body's `## Scope` section, ignoring headings inside a code fence."""
        out, fence, inside = [], False, False
        for line in (body or '').split('\n'):
            if re.match(r'^ {0,3}(```|~~~)', line):
                fence = not fence
            elif not fence and re.match(r'^##[ \t]+Scope[ \t]*$', line) and not inside:
                inside = True
                continue
            elif not fence and re.match(r'^##[ \t]', line) and inside:
                break
            if inside:
                out.append(line)
        return '\n'.join(out).strip()

    def _premise_built(self, c, run, parsed):
        """A built verdict: with evidence for every acceptance item, a close proposal for a person to confirm."""
        card = self._premise_card(c, c.n) or {}
        items = [a for a in (card.get('acceptance') or []) if isinstance(a, str)]
        evidence = [e for e in (parsed.get('evidence') or []) if isinstance(e, dict)]
        got = sorted({e.get('item') for e in evidence if _posint(e.get('item'))})
        missing = [i for i in range(1, len(items) + 1) if i not in got]
        unknown = [i for i in got if i > len(items)]
        if not items or missing or unknown:
            problems = []
            if missing:
                problems.append('no evidence for acceptance item %s' % ', '.join(str(i) for i in missing))
            if unknown:
                problems.append('evidence for item %s, which the card does not have' % ', '.join(str(i) for i in unknown))
            return self._premise_question(c, 'The check reported the card as already built, but %s.'
                                          % ('; '.join(problems) or 'the card has no acceptance items'),
                                          verdict='built')
        lines = ['The check found that every acceptance item already holds on the default branch (%s).' % run.head[:7], '']
        for e in sorted(evidence, key=lambda e: e['item']):
            lines += ['%d. %s' % (e['item'], items[e['item'] - 1]),
                      '   command: `%s`' % e.get('command', ''), '   output: %s' % e.get('output', '')]
        lines += ['', 'Run `premise-settle.sh confirm %d` in a terminal (or use the board page) to close it as built, '
                      'or move the card to Ready to reject this and start it anyway.' % c.n]
        proposal = {'kind': 'close', 'head': run.head,
                    'evidence': [{'item': e['item'], 'command': e.get('command', ''), 'output': e.get('output', '')}
                                 for e in evidence]}
        return self._premise_question(c, '\n'.join(lines), proposal, _PREMISE_CLOSE, 'built')

    def _premise_stale(self, c, run, parsed):
        """A stale verdict: a rewrite proposal when the checker gave one, else its summary as a plain question."""
        summary = (parsed.get('summary') or '').strip()
        proposed = parsed.get('proposal')
        if not isinstance(proposed, dict):
            return self._premise_question(c, summary or 'The check found the card stale and proposed no rewrite.',
                                          verdict='stale')
        card = self._premise_card(c, c.n) or {}
        current = [a for a in (card.get('acceptance') or []) if isinstance(a, str)]
        acceptance = [a for a in (proposed.get('acceptance') or []) if isinstance(a, str)]
        scope = proposed.get('scope') or ''
        lines = [summary, '', 'Current Scope:', self._scope_section(card.get('body')), '',
                 'Current acceptance:'] + ['- ' + a for a in current] + [
                 '', 'Proposed Scope:', scope, '', 'Proposed acceptance:'] + ['- ' + a for a in acceptance] + [
                 '', 'Run `premise-settle.sh approve %d` in a terminal (or use the board page) to apply it, '
                     'or move the card to Ready to reject it and start it as it is.' % c.n]
        proposal = {'kind': 'rewrite', 'head': run.head, 'scope': scope, 'acceptance': acceptance, 'summary': summary}
        return self._premise_question(c, '\n'.join(lines), proposal, _PREMISE_REWRITE, 'stale')

    def _blocked(self, run, parsed, final):
        c = run.c
        prior = run.prior if run.prior in c.states() else None
        if prior is None:
            raise _Invalid('state', run.prior)
        if prior == 'merging':
            c.merge_soft(_LEFT_MERGING)
        blocked_by = parsed.get('blocked_by')
        reason = (parsed.get('for_the_card') or '').strip() or 'the %s reported blocked' % run.role
        if run.conflict:
            c.merge({'blocked_from': prior, 'blocked_findings': run.conflict, 'no_progress_block': None,
                     'blocking_pr': blocked_by if _posint(blocked_by) else None})
            c.move('blocked')
            c.comment_soft('Blocked: the fixer could not resolve the merge conflicts (%s).\n\n%s'
                           % (', '.join(f['text'] for f in run.conflict), reason))
        elif _posint(blocked_by):
            c.merge({'blocking_pr': blocked_by, 'blocked_from': prior, 'no_progress_block': None})
            c.move('blocked')
        else:
            entries = self._severe(parsed.get('findings')) or [{'severity': 'Important', 'text': reason}]
            c.merge({'blocked_from': prior, 'blocked_findings': entries, 'no_progress_block': None})
            c.move('blocked')
            c.comment_soft('Blocked by the %s.\n\n%s' % (run.role, '\n'.join(
                '- [%s] %s' % (e['severity'], e['text']) for e in entries)))
        final['state'] = 'blocked'

    def _conflict_done(self, run, final):
        c = run.c
        pr, worktree = c.pr(c.note().get('pr')), c.worktree()
        remote = self.gh(self.root, 'pr', 'view', str(pr), '--repo', c.repo(), '--json', 'headRefOid', '--jq',
                         '.headRefOid')
        local = self.git(worktree, 'rev-parse', 'HEAD')
        remote_head, local_head = remote.stdout.strip(), local.stdout.strip()
        if remote.timed_out or remote.rc != 0 or local.rc != 0 or not remote_head:
            raise _Fail('could not verify the pushed resolution on the PR head')
        if remote_head != local_head:
            raise _Fail('the PR head %s does not hold the fixer\'s pushed resolution %s'
                        % (remote_head[:7], local_head[:7]))
        c.step('review-stages.sh', 'route', c.n, pr)
        c.move('in_review')
        if run.prior == 'merging':
            final.update(_LEFT_MERGING)
        final.update(state='in_review', conflicted_files=None, last_review=None, reviews=None, round=1, stage=None,
                     reviewed_stages=[], blocking_pr=None, blocked_from=None, blocked_findings=[])

    def _block_stage(self, run, line):
        """Provider stage exit 7: the diff is unusable, so block the card from review_<stage>."""
        c = run.c
        c.move('blocked')
        entries = [{'severity': 'Important', 'text': line or 'stage review refused the diff'}]
        c.merge({'blocked_from': 'review_' + run.stage, 'blocked_findings': entries})
        c.merge_soft(dict(_RESET, state='blocked'))
        c.comment_soft('Blocked: %s' % entries[0]['text'])
        return Outcome(c.n, True, False, None)

    def _followups(self, run, parsed, note):
        c = run.c
        pending = note.get('pending_followups') if isinstance(note.get('pending_followups'), dict) else {}
        oos = _union(pending.get('out_of_scope') or [], parsed.get('out_of_scope') or [])
        bugs = _union(pending.get('bugs') or [], parsed.get('bugs') or [])
        if not oos and not bugs:
            return
        pr = note.get('pr') or parsed.get('pr') or pending.get('pr') or c.row.get('pr')
        if pr is None:
            c.warn('follow-ups on #%d are held until a PR is known' % c.n)
            c.merge_soft({'pending_followups': {'out_of_scope': oos, 'bugs': bugs, 'pr': None}})
            return
        if not _posint(pr):
            raise _Invalid('pr', pr)
        result = c.soft('file-followups.sh', c.n, pr, c._file({'out_of_scope': oos, 'bugs': bugs}))
        printed = None if result.timed_out else _json(result.stdout)
        printed = printed if isinstance(printed, dict) else None
        if result.rc == 0 and not result.timed_out and printed is not None:
            c.merge_soft({'out_of_scope_created': printed.get('out_of_scope_created') or [],
                          'bugs_filed': printed.get('bugs_filed') or [], 'pending_followups': None})
            return
        scope, filed = (printed or {}).get('out_of_scope_created') or [], (printed or {}).get('bugs_filed') or []
        left_oos, left_bugs = _left(oos, scope), _left(bugs, filed)
        c.warn('file-followups.sh filed only part of the follow-ups on #%d: %s'
               % (c.n, 'timed out' if result.timed_out else _first_line(result.stderr) or 'exit %d' % result.rc))
        c.merge_soft({'out_of_scope_created': scope, 'bugs_filed': filed,
                      'pending_followups': {'out_of_scope': left_oos, 'bugs': left_bugs, 'pr': pr}
                      if left_oos or left_bugs else None})

    # script-only actions --------------------------------------------------------------------------------
    def _do_advance_stage(self, c):
        stage = c.row.get('stage')
        name = stage.get('name') if isinstance(stage, dict) else None
        if not isinstance(name, str) or not _STAGE.fullmatch(name):
            raise _Invalid('stage', name)
        target = c.state_name('review_' + name)
        leaving = c.state_name(c.row.get('state'))
        reviewed = list(c.note().get('reviewed_stages') or [])
        if leaving.startswith('review_') and leaving[len('review_'):] not in reviewed:
            reviewed.append(leaving[len('review_'):])
        c.move(target)
        c.merge(dict(_RESET, state=target, stage=name, round=1, reviewed_stages=reviewed))

    def _do_move_to_review(self, c):
        # a card found in a retired review_<name> column goes back to in_review; reviewed_stages stays
        leaving = c.state_name(c.row.get('state'))
        if not leaving.startswith('review_'):
            raise _Invalid('state', leaving)
        c.move('in_review')
        c.merge(dict(_RESET, state='in_review', stage=None))

    def _do_update_branch(self, c):
        branch, worktree = c.branch(), c.worktree()
        pr = c.pr(c.note().get('pr') if c.row.get('pr') is None else None)
        c.step('worktree.sh', 'create', c.n, branch, worktree)
        c.step('update-branch.sh', c.n, pr, branch, worktree)
        # a clean update merged everything, so a conflict recorded earlier is stale
        c.merge_soft(dict(_RESET, conflicted_files=None))

    def _do_land(self, c):
        # stack-land.sh: exit 3 (the parent has not landed on the default branch yet) and 4 (it set stack.attention
        # and commented) are answers, not failures; any other non-zero exit counts one failure
        branch, worktree = c.branch(), c.worktree()
        fallback = c.note().get('pr') if c.row.get('pr') is None else None
        pr = '-' if c.row.get('pr') is None and fallback is None else c.pr(fallback)
        c.step('worktree.sh', 'create', c.n, branch, worktree)
        result = c.soft('stack-land.sh', c.n, pr, branch, worktree)
        if result.timed_out:
            raise _Fail('stack-land.sh timed out')
        if result.rc in (3, 4):
            return
        if result.rc != 0:
            raise _Fail(_first_line(result.stderr) or 'stack-land.sh exited %d' % result.rc)
        # a landing merged the parent and updated the branch cleanly: a conflict recorded before it is stale
        c.merge_soft(dict(_RESET, conflicted_files=None))

    def _do_block(self, c):
        reason = c.row.get('reason')
        if not isinstance(reason, str) or not reason.strip():
            raise _Invalid('reason', reason)
        came_from = c.state_name(c.row.get('state'))
        if came_from not in c.states()[1:c.states().index('human_qa')]:  # ready .. review_<stage>
            raise _Invalid('state', came_from)
        left = _LEFT_MERGING if came_from == 'merging' else {}
        match = _NO_PROGRESS.match(reason)
        # The only blocks planned from in_progress are for no progress: marked, so the planner never returns
        # such a card to Ready as it does one the implementor blocked
        left = dict(left, no_progress_block=True if match or came_from == 'in_progress' else None)
        if match:
            c.merge({'blocking_pr': None})
            entries = [{'severity': 'Important', 'text': reason}]
            c.move('blocked')
            c.merge_soft(dict(_RESET, state='blocked', blocked_from=came_from, blocked_findings=entries, **left))
            c.comment_soft('This card was blocked because its action made no progress %s times in a row.\n\n'
                           'Last error: `%s`\n\nA person must fix the cause and then move the card back.'
                           % (match.group(1), ' '.join(match.group(2).split())))
            return
        if reason.startswith(_REVIEW_LOOP):
            return self._block_review_loop(c, reason, came_from, left)
        review = review_for(c.note(), None, c.row.get('state'))
        found = [{'severity': f['severity'], 'text': f.get('text', '')}
                 for f in ((review or {}).get('findings') or [])
                 if isinstance(f, dict) and f.get('severity') in _SEVERE]
        entries = found or [{'severity': 'Important', 'text': reason}]
        c.move('blocked')
        c.merge_soft(dict(_RESET, state='blocked', blocked_from=came_from, blocked_findings=entries, **left))
        c.comment_soft('Blocked: ' + reason + '\n\n' + '\n'.join('- [%s] %s' % (e['severity'], e['text'])
                                                               for e in entries))

    def _block_review_loop(self, c, reason, came_from, left):
        """The reviewers keep re-reviewing one head with the same red checks and no fixer: stop for a person. The
        lap count is cleared, so a person who moves the card back gets a fresh count."""
        head = c.row.get('head_sha')
        if not (isinstance(head, str) and re.fullmatch(r'[0-9a-f]{40}', head)):
            raise _Invalid('head_sha', head)
        checks = [chk for chk in (c.row.get('red_checks') or [])
                  if isinstance(chk, dict) and isinstance(chk.get('name'), str)]
        c.move('blocked')
        c.merge_soft(dict(_RESET, state='blocked', blocked_from=came_from, review_laps=None,
                          blocked_findings=[{'severity': 'Important', 'text': reason}], **left))
        lines = ['- `%s`%s' % (chk['name'], ' (%s)' % chk['detailsUrl'] if isinstance(chk.get('detailsUrl'), str)
                                else '') for chk in checks] or ['- none']
        c.comment_soft(
            'Blocked: %s\n\nThe reviewers reviewed PR head `%s` again and again with no fixer between them, and the '
            'red checks did not change:\n\n%s\n\nAnother review of this head would only repeat the last one.\n\n'
            'To release the card: fix the cause on the PR branch (or re-run the checks once it is fixed elsewhere), '
            'then move the card back to In Review. Moving it back starts the lap count again.'
            % (reason, head, '\n'.join(lines)))

    def _qa_summary(self, command, worktree):
        try:
            result = scripts.run_argv(worktree, ['bash', '-c', command], timeout=QA_BUILD_TIMEOUT)
        except OSError as exc:
            return 'QA build `%s` could not run: %s\n' % (command, exc)
        lines = (result.stdout + result.stderr).splitlines()[-20:]
        status = 'timed out' if result.timed_out else 'exit %d' % result.rc
        return 'QA build `%s`: %s\n\n```\n%s\n```\n' % (command, status, '\n'.join(lines))

    def _do_to_human_qa(self, c):
        worktree, pr = c.worktree(), c.pr()
        command = (c.config.get('commands') or {}).get('qa_build')
        summary = (self._qa_summary(command, worktree) if isinstance(command, str) and command.strip()
                   else 'No QA build is configured.\n')
        flags = ['--qa-summary', c._file(summary)]
        c.move('human_qa')
        result = c.soft('human-qa-handoff.sh', *(flags + [c.n, pr]))
        if result.rc != 0 or result.timed_out:
            c.warn('human-qa-handoff.sh failed: ' + (_first_line(result.stderr) or 'no output'))
        c.merge_soft(dict(_RESET, state='human_qa'))

    def _do_mark_ready(self, c):
        pr, repo = c.pr(), c.repo()
        result = self.gh(self.root, 'pr', 'ready', str(pr), '--repo', repo)
        if result.timed_out or result.rc != 0:
            raise _Fail(_first_line(result.stderr) or 'gh pr ready failed')
        c.merge_soft(dict(_RESET))

    def _do_verify_main(self, c):
        pr = c.pr()
        result = c.soft('verify-main.sh', c.n, pr, timeout=VERIFY_TIMEOUT)
        checked, problem = None, None
        if result.timed_out:
            problem = 'verify-main.sh timed out'
        elif result.rc != 0:
            problem = _first_line(result.stderr) or 'verify-main.sh exited %d' % result.rc
        else:
            data = _json(result.stdout)
            if (isinstance(data, dict) and isinstance(data.get('commit'), str) and data['commit']
                    and isinstance(data.get('ok'), bool) and isinstance(data.get('results'), list)):
                checked = data
                if data['ok'] is not True:
                    problem = 'commit %s is red' % data['commit']
                    if data.get('p0_card') is not None:
                        problem += ' (p0_card #%s)' % data['p0_card']
            else:
                problem = 'malformed verify-main.sh result'
        patch = {'main_check': checked} if checked else {}
        patch.update(c.failure_patch(problem) if problem else _RESET)
        try:
            if patch:
                c.merge(patch)
        except _Fail as exc:
            if problem is None:
                problem = 'could not record main_check: ' + str(exc)
                c.merge_soft(c.failure_patch(problem))
        if problem:
            self.state.event('action_failed', card=c.n, action='verify_main', error=problem)
            self.state.pause('main verification failed for #%d: %s' % (c.n, problem))

    def _do_finish(self, c):
        card = _json(c.step('board-read.sh', c.n).stdout)
        body = card.get('body') if isinstance(card, dict) else None
        if not isinstance(body, str):
            raise _Fail('board-read.sh printed no card body')
        merging = c.row.get('state') == 'merging'
        came_from = 'merging' if merging else 'in_review'
        # A merging card finishes only after the merger's after_merge, which already ran these steps
        ran = merging and (c.note().get('merger') or {}).get('mode') == 'after_merge'
        if _AFTER_MERGE.search(body) and not ran:
            merged = self._after_merge_steps(c, body)
            if merged['outcome'] == 'blocked':
                return self._after_merge_blocked(c, merged, came_from)
        c.move('done')
        c.reached_done = True
        c.merge_soft(dict(_RESET, state='done', **(_LEFT_MERGING if merging else {})))

    def _after_merge_steps(self, c, body, extra=None):
        merged = _json(c.step('after-merge.sh', 'run', c._file(body)).stdout)
        if not isinstance(merged, dict) or merged.get('outcome') not in ('done', 'blocked'):
            raise _Fail('after-merge.sh printed an unexpected result')
        # Port of the script's behaviour: the note key is after_merge_results, a list of {command, exit}.
        c.merge(dict(extra or {}, after_merge_results=[
            {'command': r['command'], 'exit': r['exit']} for r in (merged.get('results') or [])
            if isinstance(r, dict) and isinstance(r.get('command'), str) and r['command']
            and isinstance(r.get('exit'), int) and not isinstance(r.get('exit'), bool)]))
        return merged

    def _after_merge_blocked(self, c, merged, came_from):
        c.move('blocked')
        c.merge_soft(dict(_RESET, state='blocked', blocked_from=came_from,
                          **(_LEFT_MERGING if came_from == 'merging' else {})))
        if isinstance(merged.get('comment'), str) and merged['comment'].strip():
            c.comment_soft(merged['comment'])

    # the merger (spec section 6) -----------------------------------------------------------------------
    @staticmethod
    def _head(value):
        if not isinstance(value, str) or not _HEAD.fullmatch(value):
            raise _Invalid('head', value)
        return value

    def _do_after_merge(self, c):
        pr, head = c.pr(), self._head(c.row.get('head_sha'))
        card = self._read_card(c)
        body = card.get('body') if isinstance(card.get('body'), str) else ''
        # The card's own ## After merge steps run first, once per merged head (a restart does not rerun them)
        if _AFTER_MERGE.search(body) and c.note().get('after_merge_head') != head:
            merged = self._after_merge_steps(c, body, {'after_merge_head': head})
            if merged['outcome'] == 'blocked':
                c.merge_soft({'after_merge_head': None})
                return self._after_merge_blocked(c, merged, 'merging')
        if not _AFTER_MERGE.search(body) and self._default_persona_only(c):
            # Nothing to run after the merge: record the result a merger would have reported; the planner then
            # plans finish and the merge lane is free (no session to hold it)
            c.merge(dict(_RESET, merger={'mode': 'after_merge', 'status': 'done', 'head': head}))
            return Outcome(c.n, True, False, None)
        return self._dispatch_merger(c, 'after_merge', pr, head, card,
                                     {'pr_head': head, 'merge_commit': self._merge_commit(c, pr)})

    def _default_persona_only(self, c):
        """True when the resolved merger persona is the plugin default with nothing appended: it lists no
        after-merge steps, so a session would run nothing."""
        merge = c.config.get('merge') if isinstance(c.config.get('merge'), dict) else {}
        append = merge.get('persona_append')
        if merge.get('persona') is not None or (isinstance(append, str) and append.strip()):
            return False
        return not (self.root / '.fleet-board' / 'merger.md').is_file()

    def _merge_commit(self, c, pr):
        """The commit the merge put on the base branch (`gh pr view --json mergeCommit`); under a squash merge
        it is not the PR head. 'unknown' when gh cannot say."""
        result = self.gh(self.root, 'pr', 'view', str(pr), '--repo', c.repo(), '--json', 'mergeCommit')
        data = _json(result.stdout) if result.rc == 0 and not result.timed_out else None
        commit = data.get('mergeCommit') if isinstance(data, dict) else None
        oid = commit.get('oid') if isinstance(commit, dict) else None
        return oid if isinstance(oid, str) and _HEAD.fullmatch(oid) else 'unknown'

    def _do_merge_refusal(self, c):
        detail = c.row.get('merger_detail')
        if not isinstance(detail, dict):
            stored = c.note().get('merge_refusal')
            detail = stored if isinstance(stored, dict) else {}
        pr = detail.get('pr', c.row.get('pr'))
        if not _posint(pr):
            raise _Invalid('pr', pr)
        head = self._head(detail.get('head') or c.row.get('head_sha'))
        reason = _first_line(detail.get('reason')) or 'the merge was refused'
        refusal = {'pr': pr, 'head': head, 'reason': reason}
        if isinstance(detail.get('required_check'), str) and _first_line(detail['required_check']):
            refusal['required_check'] = _first_line(detail['required_check'])
        if self._retried(c.note(), head):   # spec section 6: a second refusal after a retry is attention
            return self._merger_attention(c, 'refusal', 'merge refused again after a retry: %s' % reason, head)
        card = self._read_card(c)
        return self._dispatch_merger(c, 'refusal', pr, head, card, {'refusal': refusal})

    def _dispatch_merger(self, c, mode, pr, head, card, extra):
        try:
            persona = self._persona(c, pr)
        except _Attention as exc:
            return self._merger_attention(c, mode, str(exc), head)
        dispatch = resolver.resolve(c.config, c.row)
        if dispatch is None or dispatch.runner != 'claude' or not dispatch.agent:
            raise _Fail('%s names no agent' % c.row['action'])
        for field, value in (('agent', dispatch.agent), ('model', dispatch.model)):
            if value is not None and not (isinstance(value, str) and _NAME.fullmatch(value)):
                raise _Invalid(field, value)
        run = _Run(c, c.action, dispatch, 'merger', '', prior='merging', mode=mode, head=head, pr_number=pr,
                   refusal=extra.get('refusal'), guard=self._guard_snapshot(c, card))
        inputs = dict(extra, number=c.n, title=card.get('title'), pr=pr, mode=mode, persona=persona,
                      persona_hash=hashlib.sha256(persona.encode()).hexdigest(),
                      config=json.dumps(c.config, indent=2, sort_keys=True), scripts=str(self.plugin_dir / 'scripts'))
        run.prompt = run.base_prompt = role_prompt('merger', inputs, c.tmp)
        run.attempts_before = None
        self._launch(run)
        return 'session'

    def _guard_snapshot(self, c, card):
        """What a merger session must leave alone: .fleet-board.yml, the resolved persona file and the card's state."""
        return {'.fleet-board.yml': self._hash(self.root / '.fleet-board.yml'),
                self._persona_label(c): self._hash(self._persona_file(c)),
                'card state': card.get('state')}

    def _role_snapshot(self, card):
        """What an implementor, reviewer or fixer session must leave alone: .fleet-board.yml and the card's state."""
        return {'.fleet-board.yml': self._hash(self.root / '.fleet-board.yml'), 'card state': card.get('state')}

    @staticmethod
    def _hash(path):
        try:
            return hashlib.sha256(Path(path).read_bytes()).hexdigest()
        except OSError:
            return None

    def _persona_file(self, c):
        merge = c.config.get('merge') if isinstance(c.config.get('merge'), dict) else {}
        configured = merge.get('persona')
        if isinstance(configured, str) and configured:
            return self.root / configured
        local = self.root / '.fleet-board' / 'merger.md'
        return local if local.is_file() else DEFAULT_PERSONA

    def _persona_label(self, c):
        path = self._persona_file(c)
        try:
            return str(path.relative_to(self.root))
        except ValueError:
            return 'persona file ' + path.name

    def _guard_tripped(self, run):
        """After a merger session: pause the board and set the card's attention when it changed a guarded thing."""
        c = run.c
        guard = getattr(run, 'guard', None)
        if not guard:
            return None
        try:
            state = self._read_card(c).get('state')
        except _Fail:
            state = None
        now = (self._guard_snapshot(c, {'state': state}) if run.role == 'merger'
               else self._role_snapshot({'state': state}))
        changed = [name for name, value in guard.items() if now[name] != value]
        if not changed:
            return None
        reason = '%s session changed %s' % (run.role, ', '.join(changed))
        self.state.pause(reason)
        if run.role == 'architect':
            # a record never writes the Done card's note: the pause and the event are for a person
            self.state.event('attention', card=c.n, role=run.role, reason=reason)
        elif run.role == 'merger':
            self._merger_attention(c, run.mode, reason, run.head)
        else:
            c.merge(dict(_RESET, role_guard={'role': run.role, 'status': 'attention', 'reason': reason}))
            self.state.set_attention(c.n, reason)
            self.state.event('attention', card=c.n, role=run.role, reason=reason)
        return Outcome(c.n, False, False, None)

    def _persona(self, c, pr):
        """The persona text (spec section 6): merge.persona null -> .fleet-board/merger.md when present, else the
        plugin default; a set path that is missing is attention, never a fallback; merge.persona_append follows.
        A git-tracked persona that this PR changed is never used."""
        merge = c.config.get('merge') if isinstance(c.config.get('merge'), dict) else {}
        configured = merge.get('persona')
        if configured is None:
            local = self.root / '.fleet-board' / 'merger.md'
            path, rel = (local, '.fleet-board/merger.md') if local.is_file() else (DEFAULT_PERSONA, None)
        else:
            shown = _first_line(str(configured))
            if (not isinstance(configured, str) or not configured or configured.startswith('/')
                    or '..' in configured.split('/') or not (self.root / configured).is_file()):
                raise _Attention('merge.persona not found: %s' % shown)
            path, rel = self.root / configured, configured
        if rel is not None and self._persona_changed(c, rel, pr):
            raise _Attention('persona changed by this PR')
        # roles.resolve_persona returns the base text with merge.persona_append (inline text) already appended
        try:
            resolved = _roles.resolve_persona(self.root, c.config)
        except OSError as exc:
            raise _Attention('persona unreadable: %s' % _first_line(str(exc)))
        if resolved.warnings:
            # resolve_persona fell back to the default; a set path that cannot be read is attention
            raise _Attention('persona unreadable: %s' % _first_line(str(resolved.warnings[0])))
        return resolved.text

    def _tracked(self, rel):
        """True when git tracks `rel`. Only ls-files' own "did not match" (exit 1) means untracked; any other
        failure is unknown and fails closed."""
        result = self.git(self.root, 'ls-files', '--error-unmatch', '--', rel)
        if result.rc == 0 and not result.timed_out:
            return True
        if result.rc == 1 and not result.timed_out and 'did not match' in (result.stderr or ''):
            return False
        raise _Fail('git ls-files %s: %s' % (rel, _first_line(result.stderr) or 'exit %d' % result.rc))

    def _persona_paths(self, rel):
        """The repo-relative paths a PR could change the persona through: the configured path normalised as git
        and gh print it, and, for a symlink, its resolved target (outside the repository is attention)."""
        norm = posixpath.normpath(rel.replace('\\', '/'))
        if norm in ('.', '') or norm.startswith('../') or norm.startswith('/'):
            raise _Attention('merge.persona not found: %s' % _first_line(rel))
        names = [norm]
        target = os.path.realpath(str(self.root / norm))
        root = os.path.realpath(str(self.root))
        if os.path.islink(str(self.root / norm)) or target != os.path.join(root, norm):
            if os.path.commonpath([root, target]) != root:
                raise _Attention('persona symlink points outside the repository')
            names.append(posixpath.normpath(os.path.relpath(target, root).replace(os.sep, '/')))
        return list(dict.fromkeys(names))

    def _persona_changed(self, c, rel, pr):
        candidates = self._persona_paths(rel)
        if not any([self._tracked(name) for name in candidates]):
            return False   # untracked (the store is kept out of git): no PR can have changed it
        result = self.gh(self.root, 'pr', 'view', str(pr), '--repo', c.repo(), '--json', 'files')
        data = _json(result.stdout) if result.rc == 0 and not result.timed_out else None
        files = data.get('files') if isinstance(data, dict) else None
        if not isinstance(files, list):
            raise _Fail(_first_line(result.stderr) or 'could not read the files of PR #%d' % pr)
        names = {posixpath.normpath(f['path']) for f in files if isinstance(f, dict) and isinstance(f.get('path'), str)}
        if any(name in names for name in candidates):
            return True
        if len(files) >= PR_FILES_LIMIT:
            raise _Attention('persona check: PR #%d lists %d files, so it may have changed the persona'
                             % (pr, len(files)))
        return False

    def _merger_attention(self, c, mode, reason, head, verified=None):
        # pending_merge goes: a person who clears the attention lets the card merge again under a new operation
        # key, which merge-reviewed.sh refuses (exit 3, the lane pauses the board) over the refused one's marker
        # The card goes to Blocked, the column a person watches; moving it out clears merger, merge_refusal and
        # merge_retry (move.sh), and the planner never unblocks a card that came from Merging on its own
        patch = dict(_RESET, pending_merge=None, state='blocked', blocked_from='merging',
                     merger={'mode': mode, 'status': 'attention', 'reason': reason, 'head': head})
        if verified is not None:
            patch['last_verified'] = verified
        c.merge(patch)
        c.move('blocked')
        self.state.set_attention(c.n, reason)
        self.state.event('attention', card=c.n, mode=mode, reason=reason)
        if mode == 'after_merge':
            todo = ('The PR is merged. Fix the cause, then move the card to Merging to run the after-merge steps '
                    'again, or to Done to finish without them.')
        else:
            todo = ('The PR is still open. Fix the cause, then move the card to In Review; the planner merges it '
                    'when the review at that head is clean and its checks are green.')
        c.comment_soft('Waiting for a person: %s\n\n%s' % (reason, todo))

    @staticmethod
    def _merger_reason(parsed):
        for finding in parsed.get('findings') or []:
            if isinstance(finding, dict) and _first_line(finding.get('text')):
                return _first_line(finding['text'])
        return _first_line(parsed.get('for_the_card')) or 'the merger asked for attention'

    def _apply_merger(self, run, parsed):
        c, mode, status, head = run.c, run.mode, parsed.get('status'), run.head
        verified = (parsed.get('verified') or {}).get('line')
        record = {'mode': mode, 'status': status, 'head': head}
        left = dict(_RESET, merger=record, last_verified=verified, **_LEFT_MERGING)
        if mode == 'after_merge' and status == 'done':
            c.merge(dict(_RESET, merger=record, last_verified=verified))
            c.move('done')
            c.reached_done = True
            c.merge_soft(dict(left, state='done'))
            return
        if mode == 'refusal' and status == 'retry':
            if self._retried(c.note(), head):
                return self._merger_attention(c, mode, 'merge refused again after a retry: %s'
                                              % run.refusal['reason'], head, verified)
            backoff = (c.config.get('supervisor') or {}).get('retry_backoff_seconds')
            if not isinstance(backoff, (int, float)) or isinstance(backoff, bool) or backoff < 0:
                backoff = 60
            after = _iso(self.clock() + backoff)
            # pending_merge goes too: merge-reviewed.sh refuses a new operation key over a stale marker
            c.merge(dict(left, merge_retry={'pr': run.pr_number, 'head': head, 'after': after}))
            self.state.event('merge_retry', card=c.n, after=after)
            return
        if mode == 'refusal' and status == 'fix':
            return self._refusal_fix(run, left)
        return self._merger_attention(c, mode, self._merger_reason(parsed), head, verified)

    @staticmethod
    def _retried(note, head):
        retry = note.get('merge_retry')
        return (isinstance(retry, dict) and isinstance(retry.get('head'), str) and isinstance(head, str)
                and retry['head'].lower() == head.lower())

    def _is_conflict(self, c, run):
        if _CONFLICT.search(run.refusal['reason']):
            return True
        result = self.gh(self.root, 'pr', 'view', str(run.pr_number), '--repo', c.repo(), '--json', 'mergeable',
                         '--jq', '.mergeable')
        return result.rc == 0 and not result.timed_out and result.stdout.strip() == 'CONFLICTING'

    def _refusal_fix(self, run, left):
        """fix: a conflict goes through update-branch.sh (the planner then plans the conflict fix); any other
        refusal returns to in_review with the reason as an Important finding, so the planner plans fix."""
        c, note = run.c, run.c.note()
        if self._is_conflict(c, run):
            for key in ('branch', 'worktree'):
                if not c.row.get(key):
                    c.row[key] = note.get(key)
            branch, worktree = c.branch(), c.worktree()
            c.step('worktree.sh', 'create', c.n, branch, worktree)
            before = note.get('conflicted_files') or None
            if before is not None:   # a stale list must not read as this run's conflict (nor survive a clean merge)
                c.merge({'conflicted_files': None})
            result = c.soft('update-branch.sh', c.n, run.pr_number, branch, worktree)
            if result.timed_out:
                raise _Fail('update-branch.sh timed out')
            if result.rc != 0 and not c.note().get('conflicted_files'):
                raise _Fail(_first_line(result.stderr) or 'update-branch.sh exited %d' % result.rc)
            c.move('in_review')
            c.merge(dict(left, state='in_review', stage=None))
            return
        last = note.get('last_review') if isinstance(note.get('last_review'), dict) else {}
        rounds = note.get('round') if _posint(note.get('round')) else 1
        review = dict(last, round=max(rounds, last.get('round') if _posint(last.get('round')) else 0),
                      sha=run.head, critical=0, important=1, stage=None, agent=None, provider=None,
                      findings=[{'severity': 'Important', 'text': 'merge refused: ' + run.refusal['reason']}])
        c.move('in_review')
        # The refusal is the evidence record now (stage None, so the planner judges on it); earlier per-reviewer
        # records are cleared (note.sh merge is a deep merge, so a replacement map would keep them)
        c.merge(dict(left, state='in_review', last_review=review, reviews=None, stage=None, reviewed_stages=[]))

    _RUN_ID = re.compile(r'/actions/runs/([0-9]+)(?:/|$)')

    @staticmethod
    def _red_checks(c):
        out = []
        for chk in c.row.get('red_checks') or []:
            if isinstance(chk, dict) and isinstance(chk.get('name'), str) and chk['name']:
                url = chk.get('detailsUrl')
                out.append((chk['name'], url if isinstance(url, str) else None))
        return out

    def _do_rerun_checks(self, c):
        """Re-run each red check's workflow run (failed jobs only), once per head, and record it in the note."""
        head, checks = c.row.get('head_sha'), self._red_checks(c)
        if not isinstance(head, str) or not head or not checks:
            raise _Invalid('red_checks', c.row.get('red_checks'))
        errors, seen = [], set()
        for name, url in checks:
            match = self._RUN_ID.search(url or '')
            if not match:
                errors.append('no run id in the details URL of %s' % name)
                continue
            run_id = match.group(1)
            if run_id in seen:
                continue
            seen.add(run_id)
            result = self.gh(self.root, 'run', 'rerun', run_id, '--failed', '--repo', c.repo())
            if result.timed_out or result.rc != 0:
                errors.append('gh run rerun %s failed: %s' % (run_id, 'timed out' if result.timed_out
                                                              else _first_line(result.stderr) or 'exit %d' % result.rc))
        c.merge({'checks_rerun': {'sha': head, 'checks': [n for n, _ in checks], 'at': _iso(self.clock())}})
        if errors:
            raise _Fail('; '.join(errors))

    def _do_checks_failed(self, c):
        """The re-run did not help: record the red checks as one Important finding, so the planner plans fix."""
        head, checks, note = c.row.get('head_sha'), self._red_checks(c), c.note()
        if not isinstance(head, str) or not head or not checks:
            raise _Invalid('red_checks', c.row.get('red_checks'))
        last = note.get('last_review') if isinstance(note.get('last_review'), dict) else {}
        rounds = note.get('round') if _posint(note.get('round')) else 1
        findings = [{'severity': 'Important',
                     'text': 'CI failed at %s: %s (%s)' % (head[:7], name, url or 'no details URL')}
                    for name, url in checks]
        review = dict(last, round=max(rounds, last.get('round') if _posint(last.get('round')) else 0),
                      sha=head, critical=0, important=1, stage=None, agent=None, provider=None,
                      findings=findings)
        # The failure is the evidence reviewer's finding. Every other reviewer's record stays: wiping them made the
        # planner re-run all reviewers, they reported clean over the finding, and checks_failed fired again.
        reviews = dict(note['reviews']) if isinstance(note.get('reviews'), dict) else {}
        reviews['evidence'] = review
        c.merge(dict(_RESET, last_review=review, reviews=reviews, stage=None, reviewed_stages=[]))

    def _do_unblock(self, c):
        note = c.note()
        patch = dict(_RESET, state='ready', blocking_pr=None, blocked_from=None, blocked_findings=None,
                     no_progress_block=None)
        if not (_posint(note.get('pr')) or _posint(c.row.get('pr'))):
            # Not in _RESET: the count bounds the returns of a card with no PR across its later blocks
            count = note.get('no_pr_returns')
            patch['no_pr_returns'] = (count if _posint(count) else 0) + 1
        c.move('ready')
        c.merge_soft(patch)

    def _do_file_pending(self, c):
        note = c.note()
        pending = note.get('pending_followups')
        if not isinstance(pending, dict):
            return
        pr = pending.get('pr') or note.get('pr') or c.row.get('pr')
        if pr is None and c.row.get('state') == 'blocked':
            pr = ''  # a blocked card has no PR to comment on: file-followups.sh takes an empty one
        if pr is None:
            c.warn('pending follow-ups on #%d are held until a PR is known' % c.n)
            return
        if pr != '' and not _posint(pr):
            raise _Invalid('pr', pr)
        stored = {'out_of_scope': list(pending.get('out_of_scope') or []), 'bugs': list(pending.get('bugs') or []),
                  'pr': pending.get('pr')}
        result = c.soft('file-followups.sh', c.n, pr, c._file(stored))
        printed = _json(result.stdout) if not result.timed_out else None
        if not isinstance(printed, dict):
            printed = None
        if result.rc == 0 and not result.timed_out:
            if printed is None:
                raise _Fail('file-followups.sh printed invalid JSON')
            c.merge(dict(_RESET, out_of_scope_created=printed.get('out_of_scope_created') or [],
                         bugs_filed=printed.get('bugs_filed') or [], pending_followups=None))
            return
        error = 'file-followups.sh timed out' if result.timed_out else (
            _first_line(result.stderr) or 'file-followups.sh exited %d' % result.rc)
        if printed is None:
            raise _Fail(error)
        scope, bugs = printed.get('out_of_scope_created') or [], printed.get('bugs_filed') or []

        def left(items, filed):
            titles = {str(f.get('title', '')).lower() for f in filed if isinstance(f, dict)}
            return [i for i in items if str(i.get('title', '')).lower() not in titles]
        remaining = {'out_of_scope': left(stored['out_of_scope'], scope), 'bugs': left(stored['bugs'], bugs),
                     'pr': stored['pr'] if stored['pr'] is not None else pr}
        c.warn('file-followups.sh filed only part of the follow-ups on #%d: %s' % (c.n, error))
        c.merge(dict(c.failure_patch(error), out_of_scope_created=scope, bugs_filed=bugs,
                     pending_followups=remaining if remaining['out_of_scope'] or remaining['bugs'] else None))

    def _do_skip_no_acceptance(self, c):
        if c.row.get('comment_needed') is not True:
            return
        c.comment(_SKIP_MARKER + '\n\nThis card has no acceptance criteria, so fleet-board will not start it. '
                  'Add at least one item to its Acceptance list (the card\'s acceptance field); '
                  'the card is picked up again once it has one.')
        c.merge_soft(dict(_RESET))

    def _do_skip_card_lint(self, c):
        if c.row.get('comment_needed') is not True:
            return
        marker, lint = c.row.get('lint_marker'), c.row.get('lint')
        if (not isinstance(marker, str) or not marker.startswith('<!--') or not marker.endswith('-->')
                or '\n' in marker):
            raise _Invalid('lint_marker', marker)
        if not isinstance(lint, list) or not all(isinstance(line, str) for line in lint):
            raise _Invalid('lint', lint)
        c.comment(marker + '\n\nCard lint failed, so the card stays in Ready until it is fixed:\n\n'
                  + '\n'.join('- ' + ' '.join(line.split()) for line in lint)
                  + '\n\nFix the card; the next run lints it again.')
        c.merge_soft(dict(_RESET))

    def _do_wait(self, c):
        waiting = c.row.get('waiting_on')
        if c.row.get('state') != 'ready' or not waiting:
            return
        if not isinstance(waiting, list) or not all(isinstance(r, str) and _REF.fullmatch(r) for r in waiting):
            raise _Invalid('waiting_on', waiting)
        if c.note().get('deps_commented') == waiting:
            return
        c.comment('Waiting for ' + ', '.join(waiting))
        c.merge({'deps_commented': waiting})

    def _do_skip(self, c):
        return
