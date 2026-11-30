## Status
recorded

## Findings
- none

## For the card
Recorded the merge of C12.

## Built
The epic record and epic.sh, with create, read and list.

## Decisions
- ids are allocated under a lock
- complete is derived, never stored

## Departures
- list reads the cards once per epic

## Design
revised

## Intent
The epic should also cover the board page, which the intent leaves out.

## Affects
C12, #14


VERIFIED: `bash plugins/fleet-board/tests/test-epic.sh` -> 101 checks passed
