---
kind: rule
core: false
---

# Coding-agent skills (`agent-skills/`)

Envi ships knowledge and workflows for coding agents as **skills** in the open Agent Skills
format: `agent-skills/<name>/SKILL.md` plus any resources next to it. The YAML frontmatter
holds `name`, equal to the folder name, and `description`, which is the discovery trigger and
so states *when* to use the skill.

**`agent-skills/` is content only.** Envi does not install, link or select these skills, and it
never edits an agent's instruction file (`CLAUDE.md`, `AGENTS.md`) on any machine. Whoever
integrates envi copies the skills into the skill directories of the coding agents it serves,
and which skills a machine gets is the integrator's concern, not envi's. These skills are not
the same thing as this repository's own instructions in `.agent-instructions/`: those tell an
agent how to work on envi, the skills are what envi ships.

- Add a skill: create `agent-skills/<name>/SKILL.md`. It reaches the agents with the
  integrator's next copy. A skill may reference an envi tool (`repo-cleanup` uses `gitscan`).
- Frontmatter beyond `name` and `description` (`metadata`, and `when`, `uses`, `agents` and
  `invocable` on `repo-cleanup`) is informational. Nothing in envi reads it, and agents ignore
  keys they do not define.
- Where a skill came from elsewhere, a `SOURCE.md` next to it records origin and licensing;
  that applies to skills whose upstream dropped them, which are maintained here from then on.
