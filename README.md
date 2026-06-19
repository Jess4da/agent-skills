# agent-skills

Personal agent skills, installable via [`npx skills`](https://github.com/vercel-labs/skills).

## Install

```sh
# All skills
npx skills add Jess4da/agent-skills

# A specific skill
npx skills add Jess4da/agent-skills --skill gitlab-mr-workflow

# List available skills without installing
npx skills add Jess4da/agent-skills --list
```

Add `-g` for global install (`~/.<agent>/skills/`) instead of project-scoped.

## Skills

| Name | Description |
| ---- | ----------- |
| [`gitlab-mr-workflow`](skills/gitlab-mr-workflow/SKILL.md) | Branch + commit + push + `glab mr create` with self-assignment and delete-source-branch on merge. |
