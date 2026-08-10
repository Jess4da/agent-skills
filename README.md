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
| [`init-go-huma-fiber`](skills/init-go-huma-fiber/SKILL.md) | Scaffold a Go REST service (Huma v2 + GoFiber v3 + MongoDB), or add a CRUD domain to an existing one. |

## Naming convention

Skill names are **category-first**, lowercase, hyphen-separated: `<category>-<specifics>`.

Two kinds of category are in use:

| Kind | Prefix | Meaning | Example |
| ---- | ------ | ------- | ------- |
| Platform | `gitlab-`, `github-`, `docker-` | Work performed against a specific tool or service | `gitlab-mr-workflow` |
| Action | `init-`, `migrate-`, `debug-` | A verb applied across stacks | `init-go-huma-fiber` |

The prefix is what groups skills in an alphabetical listing, so it should be the axis you would
browse by. Put the most distinguishing detail last (`init-go-huma-fiber`, not `init-service-go`).

**Tie-break:** when a skill is both platform- and action-shaped, the **platform prefix wins** — the
platform constrains the available commands and failure modes, so it is the more useful grouping. A
skill for creating a GitLab project is `gitlab-project-init`, not `init-gitlab-project`.

Constraints from the skill loader: the directory name and the `name:` field in `SKILL.md`
frontmatter must match exactly, and both must be lowercase hyphen-separated (max 64 chars). Renaming
a skill means renaming both.
