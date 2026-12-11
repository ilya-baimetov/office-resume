# Repository Guidelines

## Project Structure

This repository is an independent project and holds its own BMad skill installation.

- `.agents/skills/<skill-name>/` holds each installed skill. Start with its `SKILL.md` and resolve references relative to that skill directory.
- `.claude/skills/<skill-name>` links Claude to the corresponding directory under `.agents/skills/`.
- `skills-lock.json` records upstream sources, revisions, paths, and hashes. Check the entry for the skill you are updating.

## Shared admin console

- Update `docs/admin-console-standard.md` and the decisions logs in both Office Resume and VibeLoom CRM in the same round when a change alters the shared contract.

## Editing Conventions

Keep skill names in lowercase kebab case and preserve the `SKILL.md` filename and YAML front matter. Make shared edits under `.agents/skills/` so both environments use the same content. When refreshing an upstream skill, keep its installed files, lock entry, and Claude link in sync. Include any referenced templates or scripts needed to run the workflow.

## Local Verification

Run these checks from this directory after changing the installation.

- `python3 -m json.tool skills-lock.json >/dev/null` validates the lockfile's JSON syntax.
- `find -L .claude/skills -type l -print` lists dangling links. A healthy installation prints nothing.
- `readlink .claude/skills/bmad` should return `../../.agents/skills/bmad`. Apply the same check to any changed skill, then verify that its `SKILL.md` and referenced files resolve.

For workflow changes, open the skill through the affected environment and exercise the changed steps with a small example.

## Commits and Pull Requests

Use the conventions of the Git checkout receiving the change. In the pull request, identify the affected skills, include the upstream revision for updates, and summarize the checks you ran.
