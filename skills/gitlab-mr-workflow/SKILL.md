---
name: gitlab-mr-workflow
description: Use when the user asks to create a new branch and open a GitLab merge request (MR) for their current changes via `glab`. Triggers on phrases like "create a branch and MR", "push and create MR", "open a merge request", "create MR with glab", "branch and push with MR". Handles branch creation, commit, push, and `glab mr create` with self-assignment and delete-source-branch on merge.
---

# GitLab MR Workflow

End-to-end workflow for taking the user's uncommitted changes and turning them into a GitLab MR via `glab`, with the user assigned to themselves and the source branch set to delete on merge.

## When to use

Trigger when the user asks any variant of:

- "create a new branch and MR"
- "push and create MR with glab"
- "open a merge request"
- "create MR, assign to self, delete branch on merge"

Do NOT trigger when:

- The user is on GitHub (use `gh` instead — this skill is GitLab-only).
- The user only wants to commit, only wants to push, or only wants to create an MR for an already-pushed branch. Handle those directly without this skill's full flow.

## Prerequisites to verify

Before any action, confirm:

1. `glab auth status` shows the user is logged in. If not, stop and tell the user to run `glab auth login`.
2. The current working directory is a git repo with a `glab`-recognized remote.

## Required user inputs

Ask the user for these BEFORE any destructive action:

1. **Branch name** — propose `<user-prefix>/<short-feature-description>` (e.g., `jessada/dashboard-partner-aggregation`). Infer the prefix from the current branch if it has one (e.g., the user's current branch is `jessada/foo` → prefix is `jessada`). Otherwise ask.
2. **Branch source** — what to base the new branch on. Common options: `develop`, `main`, or current HEAD. Ask which.
3. **MR target branch** — typically `develop` or `main`. Ask which.

If the user has already specified any of these in their request, do not re-ask.

## Workflow

Execute in this order. Stop and surface errors immediately if any step fails.

### 1. Verify clean intent

Run `git status --short` and show the user what will be committed. If the working tree is clean (no changes), stop — there is nothing to MR.

### 2. Create branch from the chosen source

Always fast-forward the local source branch to its remote before branching off it. Otherwise the new branch starts behind `origin/<source-branch>` and the resulting MR will be missing recent commits.

```bash
# Fetch and fast-forward the local source branch to origin.
git fetch origin <source-branch>
git checkout <source-branch>
git merge --ff-only origin/<source-branch>

# Branch from the now-updated source.
git checkout -b <new-branch-name>
```

If `git merge --ff-only` fails (local source has diverged from origin), stop and ask the user how to proceed — do NOT force-reset their local branch.

If the user said "branch from current HEAD", skip the fetch/fast-forward and use:

```bash
git checkout -b <new-branch-name>
```

If the new branch already exists locally, stop and ask the user whether to overwrite, switch to it, or pick a different name. Do NOT silently force-create.

### 3. Stage and commit

```bash
git add -A
git commit -m "<title>

<body>"
```

For the commit message:

- **Title**: use the gitmoji pattern `<gitmoji>: <commit message>` where `<gitmoji>` is the emoji code (e.g., `:sparkles: add partner aggregation`, `:bug: fix null pointer on login`). The message part is a short imperative summary. Common gitmoji: `:sparkles:` (new feature), `:bug:` (bug fix), `:recycle:` (refactor), `:memo:` (docs), `:white_check_mark:` (tests), `:art:` (structure/format), `:zap:` (performance), `:fire:` (remove code), `:lipstick:` (UI/style), `:wrench:` (config), `:construction:` (WIP). Pick the gitmoji that best matches the primary change.
- **Body**: bullet list of the substantive changes. Pull from the conversation context — what was actually built, not "various improvements". One bullet per significant change. Omit if changes are trivial.

### 4. Push with upstream tracking

```bash
git push -u origin <new-branch-name>
```

### 5. Create the MR

```bash
glab mr create \
  --target-branch <target-branch> \
  --title "<same as commit title>" \
  --description "<MR description>" \
  --assignee @me \
  --remove-source-branch \
  --yes
```

Key flags (all are mandatory for this workflow):

- `--target-branch <target>` — the user-chosen target.
- `--assignee @me` — self-assignment.
- `--remove-source-branch` — delete source branch on merge.
- `--yes` — skip the interactive confirmation prompt.

For the MR description:

- Reuse the structure of the commit body but expand it.
- Group by **API changes**, **Implementation**, **New methods/functions**, **Tests**, etc. when relevant.
- Use markdown headings (`## Section`) and code spans for identifiers.
- Mention if mocks, generated docs, or migrations were touched.
- Note that `go build` / `go vet` / `go test` (or the project's equivalent verification) passed.

### 6. Report

After `glab mr create` succeeds, surface the MR URL to the user in your final response. The URL is in the command output — extract and quote it.

## Error handling

- `glab auth status` fails → stop, ask user to authenticate.
- `git checkout -b` fails because branch exists → stop, ask user how to proceed.
- `git push` fails with "non-fast-forward" → do NOT force-push. Stop and ask the user.
- `glab mr create` fails with "merge request already exists" → surface the existing MR URL instead of creating a new one.
- Any other unexpected failure → stop, show the error to the user, do not attempt recovery via destructive commands.

## Anti-patterns

- Do NOT use `git push --force` or `--force-with-lease` to "fix" push failures. Always stop and ask.
- Do NOT commit or push without first confirming the branch name and source with the user (unless they specified both upfront).
- Do NOT batch all 6 steps into one big shell command. Each step has its own failure mode and should be visible to the user.
- Do NOT write the MR description as a one-liner. Take the conversation context and produce a structured, useful description — the MR reviewer should be able to understand the change without re-reading the diff.
- Do NOT include `--draft` unless the user asks for it.
- Do NOT skip `--remove-source-branch` or `--assignee @me` — both are part of this skill's contract.
