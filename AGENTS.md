# openQA Agent Guidelines

Backend: Perl (Mojolicious), Minion job queue, PostgreSQL. Frontend:
JavaScript (Bootstrap).

## Build & Test Commands

- `make prepare-node-env`: Install Node.js/NPM development dependencies
  locally (e.g. `prettier`, `eslint`).
- `make tidy`: Must pass before committing (runs `perltidy` +
  `eslint/prettier`).
- `make test-checkstyle`: Must pass before committing. Runs
  `test-checkstyle-standalone` (shellcheck, yaml, shfmt, gitlint, python,
  markdown, docs, containers) plus `test-author` (`xt/*.t`: tidy, perlcritic,
  pod); the standalone target alone does not catch those.
- `make test-unit-and-integration TESTS=t/your_test.t`: Run specific tests.
- `COVERAGE=1 KEEP_DB=1 TEST_PG_PATH=/dev/shm/tpg-<id> make test-with-database
TESTS=t/your_test.t`: Run DB tests; they skip with `NOTESTS` without `TEST_PG`,
  and `test-with-database` starts a private PostgreSQL instance.
- `COVERAGE=1 make test-unit-and-integration TESTS=t/your_test.t`: Run
  specific tests with statement coverage enabled.
- `make check-line-coverage`: Check for uncovered lines in current cover_db.
- `DEVEL_COVER_DB_FORMAT=JSON cover -report text -select_re
'path/to/modified_file'`: Generate and view a fast text-based coverage report
  restricted to the specific file you changed (run this after generating the
  coverage database; the env var matches the JSON format `COVERAGE=1` writes).
- `make test-gitlint`: Must pass after creating or amending git commits.
- `make test-python`: Run the Python static checks (ruff, conventions, ty,
  vulture) and the Python unit tests with the 100% statement+branch coverage
  gate.
- `make test-python-unit-no-coverage`: Run only the Python unit tests, without
  the coverage gate.
- `make test-python-tool-versions`: Report the ruff/ty/vulture versions and fail
  below the floors declared in `dependencies.yaml`. The `openqa_ci` container
  image is authoritative: reproduce a CI-only failure inside it instead of
  downgrading a local tool or adding a suppression.
- `make test`: Full test suite.

## Conventions

- Commits: [Conventional
  Commits](https://www.conventionalcommits.org/en/v1.0.0/) format. Keep
  messages short and plain; say what changed and why in simple words. Avoid
  fancy or marketing language. Include motivation and details for "feat"
  commits. Atomic commits are REQUIRED: split refactorings, bug fixes, and
  features into separate commits.
- Pull requests: Write short, plain descriptions with the `## Summary`,
  `## Benefits`, `## Evidence` and `## Merge Danger` headers only when the
  body has multiple sections; a one-line description needs no header. Say
  what changed and why in simple words. Avoid fancy or marketing language.
- Documentation: Markdown (`.md`).
- **Frontend / JavaScript**: Modern ES6+ syntax (`const`, `let`, arrow
  functions) is REQUIRED for all new JS development.
- **No Inline Scripts**: NEVER write inline JavaScript code inside `<script>`
  blocks in Mojolicious templates (`.html.ep`). All JavaScript must reside in
  external, standalone files under `assets/javascripts/` so that it is subject to
  ESLint/Prettier validation via `make tidy`. Only tiny initializers (e.g.
  function calls inside `ready_function` helper blocks) are permitted in
  templates.
- **Parameter Validation**: Every new webserver or API route MUST validate
  all request parameters (query, body and path/stash values) it consumes via
  Mojolicious validation. Declare each expected parameter with
  `$c->validation->required(...)` or `->optional(...)` using the appropriate
  type/format check (`num`, `in`, `like`, `size`, ...), and reject the request
  with `$c->reply->validation_error({format => 'json'})` (or the route's
  native format) when `has_error` is true before using any parameter. No route
  may read untrusted parameters without a corresponding validation rule.

## Agent Guidelines

- **Planning:** Only create `.md` plan documents in `tasks/`. Do not change
  other files. Every plan MUST include test adaptations or new tests.
- **Verification:** Every code change must have corresponding test adaptations
  or new tests. `make tidy` and `make test-checkstyle` must pass before
  creating git commits.
- **Route Validation Coverage:** Any change adding or modifying a webserver or
  API route MUST include a test proving that invalid/missing parameters are
  rejected with the validation error response.
- **Strict Statement Coverage:** Full statement coverage is a hard
  requirement. You MUST run tests with `COVERAGE=1` for your specific test
  adaptations, and then run `make check-line-coverage` to verify that all
  new/modified lines are covered. Do not wait for CI/Codecov in PRs to catch
  missing coverage. Python files under `script/` and `tools/` are gated at
  100% statement and branch coverage by `make test-python`, which also runs
  `ty` and `vulture` and fails on any diagnostic. A script the packaging runs
  on an interpreter older than `requires-python` declares that version in PEP
  723 inline metadata, so `ty` does not check it as 3.12.

## Constraints

- `tasks/`: Read/write access for planning. Plans never belong to this repo:
  `tasks/` is its own git repo (`tasks/.git`, e.g. `openQA-tasks`) or links to
  it, so run `git add`/`git commit` on plan files with `tasks/` as the
  repository root, never in any checkout of this repo. The repo does not ignore
  `tasks/`, so list it in `.git/info/exclude` where the link exists. Never `rm`
  or `git rm` a plan file, and delete nothing else under `tasks/`.
- Never run `git clean` or any command that deletes unversioned files. Ask the
  user for confirmation.
- Commit message format: 50/80 rule. You MUST explicitly insert physical
  newlines to hard-wrap the body text at 80 characters.
