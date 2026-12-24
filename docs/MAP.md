# The map (experimental)

`arkestra map` draws the goal as a diagram while the team works on it: a box for each part,
arrows to the parts that need it, and in each box what arkestra knows about it.

**This is an experiment.** It may change or go away, `arkestra --help` does not list it, and
nothing else depends on it.

```
 Log in with a magic link                            2 of 5 parts done · 4m 45s

 ┌─ token store ───────── recheck 1m ─┐  ┌─ mailer ───────────────── done 2m ─┐
 │ src/token.js +85                   │  │ src/mail.js +30 -2                 │
 │ changed by login API               │  │ npm test mail ok (try 2)           │
 └──────────────────┬─────────────────┘  └──────────────────┬─────────────────┘
                    └───────────────────┬───────────────────┘
                                        ▼
                     ┌─ login API ────────────── done 1m ─┐
                     │ src/api/login.js +40               │
                     │ npm test api ok                    │
                     └──────────────────┬─────────────────┘
                    ┌───────────────────┴───────────────────┐
                    ▼                                       ▼
 ┌─ login page ────────── failed <1m ─┐  ┌╌ security review ╌╌╌╌╌╌╌╌╌╌ ready ╌┐
 │ src/pages/login.jsx +58            │  ╎ no files                           ╎
 │ the page is empty                  │  ╎ can start                          ╎
 └────────────────────────────────────┘  └╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌┘

 failed     login page: the page is empty
 recheck    token store: changed by login API, and npm test token has not
            passed since
 outside    package.json +3: in no part, changed by login API
```

1. Tell the lead, along with the goal: *Run `arkestra map --plan` and follow it for this
   goal.* It then writes down the parts, and names the part in every task it gives.
2. Run `arkestra map` in a pane or terminal of your own, in the team's folder. It keeps up by
   itself; `q` closes it.

| box     | meaning                                                                     |
|---------|-----------------------------------------------------------------------------|
| dashed  | not begun: `waits` for other parts, or is `ready`                           |
| thick   | somebody `works` on it now, or its check runs (`checks`), and for how long  |
| thin    | there is a result, and how old it is: `done`, `failed`, `recheck`, …        |

- **`done` is measured, not claimed**: the check of the part (`dispatch --check`) has passed
  since its files were last changed. If a later task changes them, the part is `recheck` until
  that check passes again, in whatever task. Without a check it stays `unchecked`, unless its
  tasks changed nothing at all.
- **`outside`** lists files that were changed but belong to no part of the plan.
- **Boxes do not move** while the team works, only when the plan or the size of the pane
  changes. The arrows go to the right if there is room and down if not; without room for
  boxes it is a list. `--shape right`, `--shape down` or `--shape list` prefers one of them.
- `arkestra map > map.txt` writes the picture once, as text.

What it cannot do: it knows only the parts that the lead wrote down, not what the code looks
like inside. A task without its part is missing in it, which the lead is told. Of a task that
changed more than 2000 files, the others are only counted. It needs `jq`.

[INTERNALS.md](INTERNALS.md#the-map-experimental) explains how it works inside.
