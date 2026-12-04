-- A made-up pilot day (2026-12-02) for scripts/pilot-tally-test.sh, plus one row on the next day and one Inbox item the
-- judge didn't make, neither of which the day's tally may count. Times are stored as the app stores them (UTC).
INSERT INTO conversations (id, position, title, createdAt, updatedAt, tokenUsage, role) VALUES
  ('conv-a', 0, 'dev-a loop', '2026-12-02 08:00:00.000', '2026-12-02 08:00:00.000', '{}', 'dev-a'),
  ('conv-b', 1, 'dev-b loop', '2026-12-02 08:00:00.000', '2026-12-02 08:00:00.000', '{}', 'dev-b');

INSERT INTO inbox_items (id, threadId, ownerChain, emitter, emitterLabel, title, situation, optionsJSON, responseMode,
                         routeBackJSON, notifyJSON, emitterTainted, state, createdAt, lastActivityAt, answerJSON) VALUES
  -- A DENY you agreed with, with a note, answered 4 minutes later.
  ('item-1', 'thread-1', 'main', 'loop', 'dev-a loop', 'Run swift build?',
   'The unattended loop wants to run `run_command`. The fleet judge refused it: it edits the release script.',
   '[]', 'choice', '{}', '{}', 0, 'answered', '2026-12-02 09:00:00.000', '2026-12-02 09:04:00.000',
   '{"chosenOptionId":"dont_run","freeText":"touches release.sh"}'),
  -- An ESCALATE you ran once, answered 2 minutes later.
  ('item-2', 'thread-2', 'main', 'loop', 'dev-b loop', 'Run swift test?',
   'The unattended loop wants to run `run_command`. The fleet judge left it to you: unsure.',
   '[]', 'choice', '{}', '{}', 0, 'answered', '2026-12-02 10:00:00.000', '2026-12-02 10:02:00.000',
   '{"chosenOptionId":"run_once"}'),
  -- A timed-out judge call, still unanswered.
  ('item-3', 'thread-3', 'main', 'loop', 'dev-b loop', 'Ready a PR?',
   'The unattended loop wants to run `vcs`. The fleet judge left it to you: it didn''t answer in time.',
   '[]', 'choice', '{}', '{}', 0, 'open', '2026-12-02 11:00:00.000', '2026-12-02 11:00:00.000', NULL),
  -- Held by the plain ladder, not the judge: not counted.
  ('item-4', 'thread-4', 'main', 'loop', 'dev-a loop', 'Run make?',
   'The unattended loop wants to run `run_command`.',
   '[]', 'choice', '{}', '{}', 0, 'open', '2026-12-02 12:00:00.000', '2026-12-02 12:00:00.000', NULL),
  -- The judge's, but the next day: not counted for 12-02.
  ('item-5', 'thread-5', 'main', 'loop', 'dev-a loop', 'Run swift build?',
   'The unattended loop wants to run `run_command`. The fleet judge left it to you: unsure.',
   '[]', 'choice', '{}', '{}', 0, 'open', '2026-12-03 09:00:00.000', '2026-12-03 09:00:00.000', NULL);

INSERT INTO inbox_loop_calls (itemId, conversationId, callJSON) VALUES
  ('item-1', 'conv-a', '{"toolName":"run_command","args":{"command":"swift build"}}'),
  ('item-2', 'conv-b', '{"toolName":"run_command","args":{"command":"swift test"}}'),
  ('item-3', 'conv-b', '{"toolName":"vcs","args":{"action":"pr_ready","pr":9}}'),
  ('item-4', 'conv-a', '{"toolName":"run_command","args":{"command":"make"}}'),
  ('item-5', 'conv-a', '{"toolName":"run_command","args":{"command":"swift build"}}');

INSERT INTO inbox_thread (itemId, kind, author, body, at) VALUES
  ('item-1', 'question', 'loop', '', '2026-12-02 09:00:00.000'),
  ('item-1', 'answer', 'owner', '', '2026-12-02 09:04:00.000'),
  ('item-2', 'question', 'loop', '', '2026-12-02 10:00:00.000'),
  ('item-2', 'answer', 'owner', '', '2026-12-02 10:02:00.000'),
  ('item-3', 'question', 'loop', '', '2026-12-02 11:00:00.000');
