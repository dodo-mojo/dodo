# dodo

A Mojo web framework with HTTP, AI, GPU kernels, vision and agent harnesses in one language and one process.

## Where things live

- `docs/design.md`: the plan everyone agreed on, with the roadmap.
- `docs/todo.md`: the v1 build order, small tasks and todos.
- `docs/adr/`: one file per major decision, nothing smaller. New ones
  start from `docs/adr/template.md`.
- `.claude/skills/`: this project's skills. Before a task, look there and use
  any skill whose description fits.

## Commands

- `pixi run ci`: every check and test, as CI runs them on this machine.
- `pixi run tests`: every test without Docker.
- `pixi run tests-db`: the database suites in Docker
  (`DODO_DB_NO_COMPOSE=1` when the databases are already up).
- `pixi run tests-gen`: after adding a test file.
- `pixi run mojo -I . tests/http/test_x.mojo`: one test file.
- `pixi run check-mistakes`: plant known bugs and check a test fails.
- `pixi run check-package`: the conda recipe matches the repo.
- `pixi run cli-build`: build the `dodo` command into `build/bin/dodo`.
- `pixi run fuzz`: the fuzzers.
- `pixi run format`: format the Mojo code.

## Working rules

### Talking with the human

- Ask every question as a quiz: a few options, your pick first and marked
  as recommended, and room for the human's own answer.
- Never take a decision that is not obvious. Ask, with a recommendation.
- Say everything in plain one-liners a child could follow. No emojis.
- Reply length: 5 lines at most.
- Never guess. Check it first (read it, run it, look at it). If you have
  not checked it, say "not checked yet".

### How work is done

- Plan first. Write code only after every decision is made.
- The goal is not the fastest finish. It is fully tested, production
  ready, well thought out, simple and beautiful.
- Follow a proper engineering standard: tests, reviews of your own work,
  clear names, small pieces.

### Code

- No clever or nested conditionals where a plain if/else reads better.

### Testing

- Code that works in theory is not done. Test it end to end, profile it,
  and fix the slow parts.
- After the tests pass, plant one mistake at a time (a wrong number, a
  skipped check, a flipped condition) and run the tests. Each mistake
  must make a test fail. If one does not, add a test that catches it.
  Then undo the mistake.

### Docs

- Everything else goes in `docs/`.
- ADRs only for major changes. Everything smaller goes in `docs/todo.md`.

### Commits and PRs

- Only PRs get a longer description.

### Building agents

- Skills are to agents what functions are to code. Give each agent job its
  own skill folder, so it can be changed on its own.
- Keep each SKILL.md short (under about 500 lines). Put heavy specs,
  templates and examples in `references/` or `assets/`.
- Words are unreliable for exact formats, parsing or repeated steps. Put
  those in code in `scripts/`.
- Do not write what the model already knows. Write the project's own
  steps, edge cases and gotchas.
