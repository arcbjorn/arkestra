# The map (experimental)

`arkestra map` draws a goal as a live diagram: a box for each part of the goal, arrows to the parts
that depend on it, and the measured state of each part.

> [!NOTE]
> The map is an experiment. It can change or disappear, `arkestra --help` does not list it, and no
> other feature depends on it.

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

## Using the map

1. Give the orchestrator your goal together with this instruction: *Run `arkestra map --plan` and
   follow it for this goal.* The orchestrator writes down the parts, and names the part in each
   task.
2. Run `arkestra map` in a pane or terminal of your own, in the team's folder. The map updates
   itself. Press `q` to close it.

| Command                     | Effect                                                                    |
|-----------------------------|---------------------------------------------------------------------------|
| `arkestra map`              | Shows the live map                                                        |
| `arkestra map > map.txt`    | Writes the map once, as text                                              |
| `arkestra map --shape <shape>` | Prefers a layout: `right`, `down`, or `list`                           |
| `arkestra map --plan`       | Prints the format of the plan, or saves a plan from standard input. The orchestrator uses it |

## Reading the map

| Box    | Meaning                                                                                     |
|--------|---------------------------------------------------------------------------------------------|
| dashed | Not started: the part `waits` for other parts, or is `ready`                                |
| thick  | In progress: a worker `works` on it, or its check runs (`checks`), with the time so far      |
| thin   | There is a result, with its age, for example `done`, `failed`, or `recheck`                  |

- **`done` is measured, not claimed.** It means that the check of the part (`dispatch --check`) has
  passed since its files were last changed.
- **`recheck`** means that a later task has changed files of the part. The part is `done` again when
  its check passes in any task.
- **`unchecked`** means that the part has a result but no check. A part whose tasks changed no files
  needs none.
- **`outside`** lists changed files that belong to no part of the plan.

Boxes move only when the plan or the size of the pane changes. The arrows point to the right if
there is enough room, and down otherwise. If the pane is too small for boxes, the map is a list.

## Limitations

- The map knows only the parts that the orchestrator wrote down, not the structure of the code.
- A task that names no part is missing from the map. arkestra points this out to the orchestrator.
- If a task changes more than 2,000 files, the map only counts the files beyond that number.
- The map needs `jq`.

[Internals](INTERNALS.md#the-map-experimental) describes the implementation.
